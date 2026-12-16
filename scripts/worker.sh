#!/usr/bin/env bash
# Sobe/derruba a stack isolada de UM worker do Patrol (WORKS-156).
#
# Uso:
#   bash workshop-e2e-stack/scripts/worker.sh up <1..3>
#   bash workshop-e2e-stack/scripts/worker.sh down <1..3>
#
# O worker usa o Postgres e o gateway S3 já no ar (db-up.sh), com banco
# workshop_db_w<k> e bucket e2e-photos-patrol-w<k> próprios. O estado fica em
# .runs/workers/w<k>/ e o ambiente resolvido em worker.env (carregue com source).
# O Fake WAHA não sobe aqui: use waha-group.sh up/down com worker.env carregado.
set -Eeuo pipefail

CMD="${1:-}"
K="${2:-}"
if [[ $# -ne 2 || ( "$CMD" != "up" && "$CMD" != "down" ) || ! "$K" =~ ^[1-3]$ ]]; then
  echo "[worker] Uso: worker.sh up|down <k> (k inteiro de 1 a 3; recebido: '${K:-}')." >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_ROOT_BASE="$(cd "$SCRIPT_DIR/.." && pwd)"
WORKER_DIR="$E2E_ROOT_BASE/.runs/workers/w$K"

# Nada de WhatsApp/portless/estado de outra stack herdado do chamador entra no worker.
sanitize_inherited_env() {
  local _v
  while IFS= read -r _v; do
    [[ -n "$_v" ]] && unset "$_v"
  done < <(compgen -v WHATSAPP_ 2>/dev/null || true)
  while IFS= read -r _v; do
    [[ -n "$_v" ]] && unset "$_v"
  done < <(compgen -v WAHA_ 2>/dev/null || true)
  unset E2E_RUNS_DIR E2E_WORKER E2E_DB_NAME E2E_S3_BUCKET
  unset E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
  unset E2E_USE_PORTLESS E2E_PORTLESS E2E_SESSION_ID
  unset E2E_PHOTOS_STORAGE E2E_WAHA_MODE E2E_WAHA_CONTAINER E2E_WAHA_VOLUME
  unset E2E_WAHA_HOST E2E_WAHA_SESSION E2E_WAHA_API_KEY E2E_WAHA_PHONE
  unset E2E_WAHA_PUSH_NAME E2E_WAHA_START_STATUS E2E_WAHA_TIMEOUT_SEC
  unset E2E_API_LOG_FILE E2E_CORS_EXTRA_ORIGINS
  unset SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE
}

sanitize_inherited_env

if [[ "$CMD" == "down" && -f "$WORKER_DIR/worker.env" ]]; then
  # shellcheck disable=SC1090,SC1091
  source "$WORKER_DIR/worker.env"
fi

# Nomes fixos do worker (independem do que veio de outra stack).
export E2E_WORKER="$K"
export E2E_RUNS_DIR="$WORKER_DIR"
export E2E_DB_NAME="workshop_db_w$K"
export E2E_S3_BUCKET="e2e-photos-patrol-w$K"
export E2E_USE_PORTLESS=0
export E2E_PHOTOS_STORAGE=1

if [[ "$CMD" == "up" ]]; then
  unset E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
  export E2E_LIB_READONLY=0
else
  export E2E_LIB_READONLY=1
fi

# shellcheck source=scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"

# O lib.sh resolveu host/porta/usuário de DB/S3 (e API_DIR, com override do
# chamador já respeitado). Fixa nomes e defaults do worker depois do source.
export E2E_WORKER="$K"
export E2E_RUNS_DIR="$WORKER_DIR"
export E2E_DB_NAME="workshop_db_w$K"
export E2E_S3_BUCKET="e2e-photos-patrol-w$K"
export E2E_USE_PORTLESS=0
export E2E_PORTLESS=0
export E2E_PHOTOS_STORAGE=1
RUNS_DIR="$WORKER_DIR"
WORKER_DIR="$E2E_RUNS_DIR"

LOGS=(api.log api-build.log proxy.log proxy-trace.jsonl proxy.stderr.log waha-mock.log waha-messages.jsonl)
DB_TOUCHED=0
ROLLBACK_DONE=0
PROTECTED_PIDS=()

db_admin() {
  PGCONNECT_TIMEOUT=5 PGPASSWORD="$E2E_DB_PASSWORD" psql \
    -h "$E2E_DB_HOST" -p "$E2E_DB_PORT" -U "$E2E_DB_USER" -d postgres \
    -v ON_ERROR_STOP=1 "$@"
}

db_available() {
  command -v psql >/dev/null 2>&1 && db_admin -tAc 'SELECT 1' >/dev/null 2>&1
}

db_exists() {
  [[ "$(db_admin -tAc "SELECT 1 FROM pg_database WHERE datname = '$E2E_DB_NAME'" 2>/dev/null || true)" == "1" ]]
}

db_owner() {
  db_admin -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = '$E2E_DB_NAME'" 2>/dev/null || true
}

foreign_owner_error() {
  local owner="$1" root="" cleanup_cmd
  echo "[worker] ERRO: banco $E2E_DB_NAME pertence a outro diretório: $owner" >&2
  if [[ "$owner" == */.runs/workers/w"$K" ]]; then
    root="${owner%/.runs/workers/w"$K"}"
    cleanup_cmd="bash $root/scripts/worker.sh down $K"
  else
    cleanup_cmd="bash <checkout-dono>/scripts/worker.sh down $K"
  fi
  echo "[worker]       Limpe a partir do checkout dono:" >&2
  echo "[worker]         $cleanup_cmd" >&2
  echo "[worker]       Se o diretório não existir mais, remova o banco manualmente:" >&2
  echo "[worker]         psql -h $E2E_DB_HOST -p $E2E_DB_PORT -U $E2E_DB_USER -d postgres -c 'DROP DATABASE \"$E2E_DB_NAME\" WITH (FORCE);'" >&2
}

preflight_up() {
  if ! db_available; then
    echo "[worker] ERRO: Postgres E2E fora do ar em $E2E_DB_HOST:$E2E_DB_PORT." >&2
    echo "[worker]       Suba os containers com: bash $E2E_ROOT/scripts/db-up.sh" >&2
    return 1
  fi
  if ! e2e_s3_healthy; then
    echo "[worker] ERRO: gateway S3 das fotos fora do ar em $(e2e_s3_endpoint)." >&2
    echo "[worker]       Suba os containers com: bash $E2E_ROOT/scripts/db-up.sh" >&2
    return 1
  fi
}

resolve_api_dir() {
  local dir="${API_DIR:-}" candidate
  if [[ -z "$dir" ]]; then
    echo "[worker] ERRO: API_DIR não configurado (veja .env / .env.example ou exporte API_DIR)." >&2
    return 1
  fi
  if [[ "$dir" != /* ]]; then
    for candidate in "$dir" "$(dirname "$E2E_ROOT")/$dir" "$E2E_ROOT/$dir"; do
      if [[ -d "$candidate" ]]; then
        dir="$candidate"
        break
      fi
    done
  fi
  if [[ ! -d "$dir" ]]; then
    echo "[worker] ERRO: API_DIR não é um diretório: $dir" >&2
    return 1
  fi
  (cd "$dir" && pwd -P)
}

pick_worker_ports() {
  local base=$((18100 + (K - 1) * 100)) end=$((18200 + (K - 1) * 100 - 1))
  local p found=0
  local -a used=()
  local -a picked=()
  while (( ${#picked[@]} < 4 )); do
    found=0
    for ((p = base; p <= end; p++)); do
      [[ " ${used[*]} " == *" $p "* ]] && continue
      if ! port_in_use "$p"; then
        picked+=("$p")
        used+=("$p")
        found=1
        break
      fi
    done
    if (( found == 0 )); then
      echo "[worker] ERRO: sem portas livres na faixa ${base}-${end} para o worker w$K." >&2
      return 1
    fi
  done
  E2E_API_PORT="${picked[0]}"
  E2E_PROXY_PORT="${picked[1]}"
  E2E_WEB_PORT="${picked[2]}"
  E2E_WAHA_PORT="${picked[3]}"
  export E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
}

protect_ancestors() {
  local p=$$ pp
  PROTECTED_PIDS=()
  while [[ "$p" =~ ^[0-9]+$ && "$p" -gt 0 ]]; do
    PROTECTED_PIDS+=("$p")
    if [[ "$p" == "1" ]]; then
      break
    fi
    pp="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ -n "$pp" && "$pp" != "$p" ]] || break
    p="$pp"
  done
}

pid_alive() {
  local pid="$1" state
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  (( pid > 1 )) || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  state="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f1 || true)"
  [[ "$state" != "Z" ]]
}

pid_is_protected() {
  local pid="$1" p
  for p in "${PROTECTED_PIDS[@]}"; do
    [[ "$p" == "$pid" ]] && return 0
  done
  return 1
}

proc_worker_dir_matches() {
  local pid="$1" val want
  val="$(tr '\0' '\n' <"/proc/$pid/environ" 2>/dev/null | sed -n 's/^E2E_RUNS_DIR=//p' | head -n1 || true)"
  [[ -n "$val" ]] || return 1
  want="$(realpath -m "$WORKER_DIR" 2>/dev/null || printf '%s' "$WORKER_DIR")"
  val="$(realpath -m "$val" 2>/dev/null || printf '%s' "$val")"
  [[ "$val" == "$want" ]]
}

proc_worker_component() {
  local pid="$1" cmd arg base first
  pid_alive "$pid" || return 1
  proc_worker_dir_matches "$pid" || return 1
  cmd="$(tr '\0' ' ' <"/proc/$pid/cmdline" 2>/dev/null || true)"
  [[ -n "$cmd" ]] || return 1
  first="${cmd%% *}"
  base="${first##*/}"
  if [[ "$cmd" == *"waha-mock.py"* ]]; then printf 'waha\n'; return 0; fi
  if [[ "$cmd" == *"proxy.py"* ]]; then printf 'proxy\n'; return 0; fi
  while IFS= read -r arg; do
    base="${arg##*/}"
    case "$base" in
      java|gradle|gradlew) printf 'api\n'; return 0 ;;
    esac
    case "$arg" in
      *GradleWrapperMain*|*bootRun*) printf 'api\n'; return 0 ;;
    esac
  done < <(tr '\0' '\n' <"/proc/$pid/cmdline" 2>/dev/null || true)
  return 1
}

find_worker_pids() {
  local d pid
  for d in /proc/[0-9]*; do
    [[ -d "$d" ]] || continue
    pid="${d##*/}"
    pid_is_protected "$pid" && continue
    proc_worker_component "$pid" >/dev/null 2>&1 || continue
    printf '%s\n' "$pid"
  done
}

warn_foreign_pidfiles() {
  local pf pid
  for pf in "$RUNS_DIR"/api.pid "$RUNS_DIR"/proxy.pid "$RUNS_DIR"/waha.pid; do
    [[ -f "$pf" ]] || continue
    pid="$(tr -dc '0-9' <"$pf" 2>/dev/null || true)"
    if [[ -n "$pid" ]] && pid_alive "$pid" && ! proc_worker_component "$pid" >/dev/null 2>&1; then
      echo "[worker] AVISO: ${pf##*/} aponta para PID $pid de outro processo; não encerrando." >&2
    fi
  done
}

stop_worker_processes() {
  protect_ancestors
  warn_foreign_pidfiles
  local -a pids=()
  local pid pgid mypgid
  mypgid="$(ps -o pgid= -p $$ 2>/dev/null | tr -d '[:space:]' || true)"
  mapfile -t pids < <(find_worker_pids || true)
  if (( ${#pids[@]} > 0 )); then
    echo "[worker] encerrando processos do worker w$K: ${pids[*]}"
    for pid in "${pids[@]}"; do
      pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ -n "$pgid" && "$pgid" == "$pid" && "$pgid" != "$mypgid" ]]; then
        kill -TERM -- "-$pgid" 2>/dev/null || true
      else
        kill -TERM "$pid" 2>/dev/null || true
      fi
    done
    for _ in $(seq 1 20); do
      mapfile -t pids < <(find_worker_pids || true)
      (( ${#pids[@]} == 0 )) && break
      sleep 0.25
    done
    if (( ${#pids[@]} > 0 )); then
      echo "[worker] SIGKILL nos processos restantes: ${pids[*]}" >&2
      for pid in "${pids[@]}"; do
        pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
        if [[ -n "$pgid" && "$pgid" == "$pid" && "$pgid" != "$mypgid" ]]; then
          kill -KILL -- "-$pgid" 2>/dev/null || true
        else
          kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    fi
  fi
  [[ -d "$RUNS_DIR" ]] && rm -f "$RUNS_DIR"/*.pid 2>/dev/null || true
  return 0
}

remove_worker_worktrees() {
  local wf="$RUNS_DIR/api.worktree" base="" wt="" d target
  if [[ -f "$wf" ]]; then
    base="$(sed -n '1p' "$wf" 2>/dev/null || true)"
    wt="$(sed -n '2p' "$wf" 2>/dev/null || true)"
    if [[ -n "$wt" && -d "$wt" ]]; then
      target="$(realpath -m "$wt" 2>/dev/null || printf '%s' "$wt")"
      if [[ "$target" == "$(realpath -m "$RUNS_DIR")"/* ]]; then
        if [[ -n "$base" && -d "$base" ]]; then
          git -C "$base" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
        else
          rm -rf "$wt"
        fi
        echo "[worker] worktree temporária da API removida ($wt)."
      fi
    fi
    rm -f "$wf"
  fi
  if [[ -d "$RUNS_DIR/worktrees" ]]; then
    for d in "$RUNS_DIR/worktrees"/*; do
      [[ -e "$d" ]] || continue
      if [[ -n "$base" && -d "$base" ]]; then
        git -C "$base" worktree remove --force "$d" 2>/dev/null || rm -rf "$d"
      else
        rm -rf "$d"
      fi
    done
    [[ -n "$base" && -d "$base" ]] && git -C "$base" worktree prune >/dev/null 2>&1 || true
    rmdir "$RUNS_DIR/worktrees" 2>/dev/null || true
  fi
  if [[ -n "${API_DIR:-}" && -d "$API_DIR" ]]; then
    git -C "$API_DIR" worktree prune >/dev/null 2>&1 || true
  fi
  return 0
}

remove_worker_markers() {
  [[ -d "$RUNS_DIR" ]] || return 0
  rm -f "$RUNS_DIR"/worker.env \
    "$RUNS_DIR"/api.whatsapp "$RUNS_DIR"/api.source "$RUNS_DIR"/api.worktree \
    "$RUNS_DIR"/waha-group.state "$RUNS_DIR"/waha.env "$RUNS_DIR"/proxy.mode \
    "$RUNS_DIR"/ports.env
  rm -f "$RUNS_DIR"/*.pid 2>/dev/null || true
}

clear_old_logs() {
  local f
  [[ -d "$RUNS_DIR" ]] || return 0
  for f in "${LOGS[@]}"; do
    rm -f "$RUNS_DIR/$f"
  done
}

# --- Postgres: posse serializada por advisory lock (janela CREATE/COMMENT) ----
db_claim_for_up() {
  local out rc=0
  DB_TOUCHED=1
  out="$(db_admin -tAq -v dbname="$E2E_DB_NAME" -v dbuser="$E2E_DB_USER" -v owner="$WORKER_DIR" <<'SQL'
SET statement_timeout = '15s';
SET lock_timeout = '15s';
SELECT pg_advisory_lock(hashtext('workshop-worker-db:' || :'dbname'));
\set db_exists f
SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'dbname') AS db_exists \gset
\set db_owner ''
\if :db_exists
SELECT COALESCE(shobj_description(oid, 'pg_database'), '') AS db_owner
FROM pg_database WHERE datname = :'dbname' \gset
\endif
SELECT (:'db_owner' <> '' AND :'db_owner' <> :'owner') AS db_foreign \gset
\if :db_foreign
\echo WORKER_DB_FOREIGN :'db_owner'
\else
\if :db_exists
SELECT format('DROP DATABASE %I WITH (FORCE)', :'dbname') \gexec
\endif
CREATE DATABASE :"dbname" OWNER :"dbuser";
COMMENT ON DATABASE :"dbname" IS :'owner';
\echo WORKER_DB_READY
\endif
SELECT pg_advisory_unlock(hashtext('workshop-worker-db:' || :'dbname'));
SQL
)" || rc=$?
  if (( rc != 0 )); then
    echo "[worker] ERRO: falha ao preparar o banco $E2E_DB_NAME (Postgres respondeu erro/timeout)." >&2
    return 1
  fi
  if grep -q '^WORKER_DB_FOREIGN ' <<<"$out"; then
    local owner="${out#*WORKER_DB_FOREIGN }"
    owner="${owner%%$'\n'*}"
    foreign_owner_error "$owner"
    return 1
  fi
  if ! grep -qx 'WORKER_DB_READY' <<<"$out"; then
    echo "[worker] ERRO: não foi possível confirmar a criação do banco $E2E_DB_NAME." >&2
    return 1
  fi
  return 0
}

db_drop_owned() {
  local out rc=0
  out="$(db_admin -tAq -v dbname="$E2E_DB_NAME" -v owner="$WORKER_DIR" <<'SQL'
SET statement_timeout = '15s';
SET lock_timeout = '15s';
SELECT pg_advisory_lock(hashtext('workshop-worker-db:' || :'dbname'));
\set db_exists f
SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'dbname') AS db_exists \gset
\set db_owner ''
\if :db_exists
SELECT COALESCE(shobj_description(oid, 'pg_database'), '') AS db_owner
FROM pg_database WHERE datname = :'dbname' \gset
\endif
SELECT (:'db_owner' <> '' AND :'db_owner' <> :'owner') AS db_foreign \gset
\if :db_foreign
\echo WORKER_DB_FOREIGN :'db_owner'
\elif :db_exists
SELECT format('DROP DATABASE %I WITH (FORCE)', :'dbname') \gexec
\echo WORKER_DB_DROPPED
\else
\echo WORKER_DB_ABSENT
\endif
SELECT pg_advisory_unlock(hashtext('workshop-worker-db:' || :'dbname'));
SQL
)" || rc=$?
  if (( rc != 0 )); then
    echo "[worker] ERRO: falha ao remover o banco $E2E_DB_NAME." >&2
    return 1
  fi
  if grep -q '^WORKER_DB_FOREIGN ' <<<"$out"; then
    local owner="${out#*WORKER_DB_FOREIGN }"
    owner="${owner%%$'\n'*}"
    echo "[worker] AVISO: banco $E2E_DB_NAME pertence a $owner; não removendo." >&2
    return 2
  fi
  if grep -qx 'WORKER_DB_DROPPED' <<<"$out"; then
    echo "[worker] banco $E2E_DB_NAME removido."
  fi
  return 0
}

# --- S3: esvazia (listagem paginada + chaves especiais) antes de deletar ------
s3_bucket_empty() {
  local bucket="$1" tmp_xml tmp_keys token="" code pages=0 is_trunc next_token
  local key
  tmp_xml="$(mktemp)"
  tmp_keys="$(mktemp)"
  : >"$tmp_keys"
  while :; do
    pages=$((pages + 1))
    if (( pages > 10000 )); then
      echo "[worker] ERRO: listagem paginada do bucket '$bucket' não terminou." >&2
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    local query="list-type=2&max-keys=1000&encoding-type=url"
    if [[ -n "$token" ]]; then
      query+="&continuation-token=$token"
    fi
    code="$(e2e_s3_curl GET "/$bucket?$query" "$tmp_xml")"
    if [[ "$code" != "200" ]]; then
      echo "[worker] ERRO: listar bucket '$bucket' -> HTTP ${code:-<sem resposta>}." >&2
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    if ! IFS=$'\t' read -r is_trunc next_token < <(python3 - "$tmp_xml" "$tmp_keys" <<'PY'
import sys
import urllib.parse
import xml.etree.ElementTree as ET

xml_path, keys_path = sys.argv[1], sys.argv[2]
try:
    root = ET.parse(xml_path).getroot()
except Exception as exc:
    print(f"xml inválido: {exc}", file=sys.stderr)
    sys.exit(1)
ns = {"s": "http://s3.amazonaws.com/doc/2006-03-01/"}
trunc = (root.findtext("s:IsTruncated", default="false", namespaces=ns) or "").lower() == "true"
token = root.findtext("s:NextContinuationToken", default="", namespaces=ns) or ""
with open(keys_path, "a", encoding="utf-8") as keys:
    for item in root.findall("s:Contents", ns):
        key = item.findtext("s:Key", default="", namespaces=ns)
        raw = urllib.parse.unquote_plus(key)
        keys.write(urllib.parse.quote(raw, safe="/") + "\n")
print(("%s\t%s" % ("true" if trunc else "false", urllib.parse.quote(token, safe=""))))
PY
    ); then
      echo "[worker] ERRO: resposta de listagem inválida do bucket '$bucket'." >&2
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    if [[ "$is_trunc" == "true" ]]; then
      if [[ -z "$next_token" ]]; then
        echo "[worker] ERRO: listagem truncada sem NextContinuationToken." >&2
        rm -f "$tmp_xml" "$tmp_keys"
        return 1
      fi
      token="$next_token"
    else
      break
    fi
  done
  local del_rc=0
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    code="$(e2e_s3_curl DELETE "/$bucket/$key")"
    case "$code" in
      200|204|404) ;;
      *)
        echo "[worker] ERRO: remover objeto do bucket '$bucket' -> HTTP ${code:-<sem resposta>}." >&2
        del_rc=1
        break
        ;;
    esac
  done <"$tmp_keys"
  rm -f "$tmp_xml" "$tmp_keys"
  return "$del_rc"
}

s3_bucket_remove_if_exists() {
  local bucket="$1" code
  if ! e2e_s3_bucket_exists "$bucket"; then
    echo "[worker] bucket '$bucket' já ausente."
    return 0
  fi
  s3_bucket_empty "$bucket" || return 1
  code="$(e2e_s3_curl DELETE "/$bucket")"
  case "$code" in
    200|204|404)
      echo "[worker] bucket '$bucket' e seus objetos removidos."
      return 0
      ;;
    *)
      echo "[worker] ERRO: remover bucket '$bucket' -> HTTP ${code:-<sem resposta>}." >&2
      return 1
      ;;
  esac
}

reset_bucket_for_up() {
  if e2e_s3_bucket_exists "$E2E_S3_BUCKET"; then
    s3_bucket_remove_if_exists "$E2E_S3_BUCKET" || return 1
  fi
  bash "$E2E_ROOT/scripts/s3-bucket.sh" "$E2E_S3_BUCKET" >/dev/null
}

remove_db_and_bucket() { # <allow_ownerless 0|1>
  local allow_empty="$1" exists=0 owner="" rc=0
  if ! db_available; then
    echo "[worker] AVISO: Postgres fora do ar; pulando banco/bucket (tmpfs, dados já sumiram)." >&2
    return 0
  fi
  if db_exists; then
    exists=1
    owner="$(db_owner)"
    if [[ -n "$owner" && "$owner" != "$WORKER_DIR" ]]; then
      echo "[worker] AVISO: banco $E2E_DB_NAME pertence a $owner; ignorando banco e bucket." >&2
      return 0
    fi
    if [[ -z "$owner" && "$allow_empty" != 1 ]]; then
      echo "[worker] AVISO: banco $E2E_DB_NAME está sem dono; não removendo." >&2
      return 0
    fi
  fi
  if e2e_s3_healthy; then
    s3_bucket_remove_if_exists "$E2E_S3_BUCKET" || rc=1
  else
    echo "[worker] AVISO: gateway S3 fora do ar; pulando bucket $E2E_S3_BUCKET (tmpfs, dados já sumiram)." >&2
  fi
  if (( exists == 1 )); then
    local drop_rc=0
    db_drop_owned || drop_rc=$?
    if (( drop_rc == 1 )); then
      rc=1
    fi
  fi
  return "$rc"
}

export_worker_env() {
  export API_DIR E2E_WORKER E2E_RUNS_DIR
  export E2E_DB_HOST E2E_DB_PORT E2E_DB_NAME E2E_DB_USER E2E_DB_PASSWORD
  export E2E_S3_HOST E2E_S3_PORT E2E_S3_REGION E2E_S3_ACCESS_KEY E2E_S3_SECRET_KEY
  export E2E_S3_BUCKET E2E_PHOTOS_STORAGE
  export E2E_USE_PORTLESS E2E_PORTLESS
  export E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
  export E2E_WAHA_HOST E2E_WAHA_SESSION E2E_WAHA_API_KEY E2E_WAHA_PHONE
  export E2E_WAHA_PUSH_NAME E2E_WAHA_START_STATUS E2E_WAHA_TIMEOUT_SEC
  export SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE=10
  local _v
  while IFS= read -r _v; do
    [[ -n "$_v" ]] && unset "$_v"
  done < <(compgen -v WHATSAPP_ 2>/dev/null || true)
  while IFS= read -r _v; do
    [[ -n "$_v" ]] && unset "$_v"
  done < <(compgen -v WAHA_ 2>/dev/null || true)
}

write_worker_env() {
  local tmp="$RUNS_DIR/worker.env.tmp.$$"
  mkdir -p "$RUNS_DIR"
  {
    printf '# Worker w%s — gerado por scripts/worker.sh em %s\n' "$K" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'export E2E_WORKER=%q\n' "$K"
    printf 'export E2E_RUNS_DIR=%q\n' "$WORKER_DIR"
    printf 'export E2E_DB_HOST=%q\n' "$E2E_DB_HOST"
    printf 'export E2E_DB_PORT=%q\n' "$E2E_DB_PORT"
    printf 'export E2E_DB_NAME=%q\n' "$E2E_DB_NAME"
    printf 'export E2E_DB_USER=%q\n' "$E2E_DB_USER"
    printf 'export E2E_DB_PASSWORD=%q\n' "$E2E_DB_PASSWORD"
    printf 'export E2E_S3_HOST=%q\n' "$E2E_S3_HOST"
    printf 'export E2E_S3_PORT=%q\n' "$E2E_S3_PORT"
    printf 'export E2E_S3_REGION=%q\n' "$E2E_S3_REGION"
    printf 'export E2E_S3_ACCESS_KEY=%q\n' "$E2E_S3_ACCESS_KEY"
    printf 'export E2E_S3_SECRET_KEY=%q\n' "$E2E_S3_SECRET_KEY"
    printf 'export E2E_S3_BUCKET=%q\n' "$E2E_S3_BUCKET"
    printf 'export E2E_PHOTOS_STORAGE=%q\n' "1"
    printf 'export E2E_USE_PORTLESS=%q\n' "0"
    printf 'export E2E_PORTLESS=%q\n' "0"
    printf 'export E2E_API_PORT=%q\n' "$E2E_API_PORT"
    printf 'export E2E_PROXY_PORT=%q\n' "$E2E_PROXY_PORT"
    printf 'export E2E_WEB_PORT=%q\n' "$E2E_WEB_PORT"
    printf 'export E2E_WAHA_PORT=%q\n' "$E2E_WAHA_PORT"
    printf 'export E2E_WAHA_HOST=%q\n' "$E2E_WAHA_HOST"
    printf 'export E2E_WAHA_SESSION=%q\n' "$E2E_WAHA_SESSION"
    printf 'export E2E_WAHA_API_KEY=%q\n' "$E2E_WAHA_API_KEY"
    printf 'export E2E_WAHA_PHONE=%q\n' "$E2E_WAHA_PHONE"
    printf 'export E2E_WAHA_PUSH_NAME=%q\n' "$E2E_WAHA_PUSH_NAME"
    printf 'export E2E_WAHA_START_STATUS=%q\n' "$E2E_WAHA_START_STATUS"
    printf 'export E2E_WAHA_TIMEOUT_SEC=%q\n' "$E2E_WAHA_TIMEOUT_SEC"
    printf 'export SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE=%q\n' "10"
    printf 'export API_DIR=%q\n' "$API_DIR"
    cat <<'EOF'
# WhatsApp/portless herdados do chamador não entram neste worker.
while IFS= read -r _worker_var; do
  [[ -n "$_worker_var" ]] && unset "$_worker_var"
done < <(compgen -v WHATSAPP_ 2>/dev/null || true)
while IFS= read -r _worker_var; do
  [[ -n "$_worker_var" ]] && unset "$_worker_var"
done < <(compgen -v WAHA_ 2>/dev/null || true)
unset _worker_var
EOF
  } >"$tmp"
  mv -f "$tmp" "$RUNS_DIR/worker.env"
}

rollback_up() {
  local rc="${1:-1}"
  if [[ "$ROLLBACK_DONE" == 1 ]]; then
    exit "$rc"
  fi
  ROLLBACK_DONE=1
  trap - ERR INT TERM
  set +e
  echo "[worker] ERRO/INTERROMPIDO durante o up do w$K (exit=$rc); desfazendo..." >&2
  stop_worker_processes || true
  remove_worker_worktrees || true
  local allow_empty=0
  [[ "$DB_TOUCHED" == 1 ]] && allow_empty=1
  if [[ "$DB_TOUCHED" == 1 ]]; then
    remove_db_and_bucket "$allow_empty" || true
  else
    if db_available && db_exists; then
      local owner
      owner="$(db_owner)"
      if [[ "$owner" == "$WORKER_DIR" ]]; then
        remove_db_and_bucket 0 || true
      fi
    fi
  fi
  remove_worker_markers || true
  echo "[worker] rollback do w$K concluído." >&2
  exit "$rc"
}

run_up() {
  preflight_up
  API_DIR="$(resolve_api_dir)" || exit 1
  if [[ ! -x "$API_DIR/gradlew" ]]; then
    echo "[worker] ERRO: gradlew não encontrado em: $API_DIR" >&2
    exit 1
  fi
  if db_exists; then
    local owner
    owner="$(db_owner)"
    if [[ -n "$owner" && "$owner" != "$WORKER_DIR" ]]; then
      foreign_owner_error "$owner"
      exit 1
    fi
  fi

  trap 'rollback_up $?' ERR
  trap 'rollback_up 130' INT
  trap 'rollback_up 143' TERM

  mkdir -p "$RUNS_DIR"
  cleanup_worker_local_up
  pick_worker_ports
  export_worker_env
  if ! db_claim_for_up; then
    echo "[worker] ERRO: banco $E2E_DB_NAME não pôde ser preparado." >&2
    rollback_up 1
  fi
  if ! reset_bucket_for_up; then
    echo "[worker] ERRO: bucket $E2E_S3_BUCKET não pôde ser preparado." >&2
    rollback_up 1
  fi
  write_worker_env

  local api_sha
  api_sha="$(git -C "$API_DIR" rev-parse HEAD 2>/dev/null || true)"
  echo "[worker] API: $API_DIR @ ${api_sha:-<sem-sha>}"

  bash "$E2E_ROOT/scripts/api-start.sh"
  bash "$E2E_ROOT/scripts/proxy-start.sh"

  if ! e2e_api_healthy; then
    echo "[worker] ERRO: API não está saudável em $(e2e_api_url)." >&2
    rollback_up 1
  fi
  if ! e2e_proxy_healthy; then
    echo "[worker] ERRO: proxy não está no ar na porta $E2E_PROXY_PORT." >&2
    rollback_up 1
  fi
  if [[ ! -f "$RUNS_DIR/api.pid" ]] || ! pid_alive "$(cat "$RUNS_DIR/api.pid" 2>/dev/null || true)"; then
    echo "[worker] ERRO: processo da API não está vivo." >&2
    rollback_up 1
  fi
  if [[ ! -f "$RUNS_DIR/proxy.pid" ]] || ! pid_alive "$(cat "$RUNS_DIR/proxy.pid" 2>/dev/null || true)"; then
    echo "[worker] ERRO: processo do proxy não está vivo." >&2
    rollback_up 1
  fi

  trap - ERR INT TERM
  echo "[worker] w$K no ar: API http://127.0.0.1:$E2E_API_PORT, proxy http://127.0.0.1:$E2E_PROXY_PORT, DB $E2E_DB_NAME, bucket $E2E_S3_BUCKET."
  echo "[worker] estado: $RUNS_DIR/worker.env"
  exit 0
}

cleanup_worker_local_up() {
  stop_worker_processes
  remove_worker_worktrees
  remove_worker_markers
  clear_old_logs
}

run_down() {
  local rc=0 db_up=0 s3_up=0 exists=0 owner=""
  trap - ERR INT TERM
  stop_worker_processes || true
  remove_worker_worktrees || true

  if db_available; then
    db_up=1
    if db_exists; then
      exists=1
      owner="$(db_owner)"
      if [[ -n "$owner" && "$owner" != "$WORKER_DIR" ]]; then
        echo "[worker] AVISO: banco $E2E_DB_NAME pertence a $owner; ignorando banco e bucket." >&2
        owner="__FOREIGN__"
      fi
    fi
  else
    echo "[worker] AVISO: Postgres fora do ar; pulando banco e bucket (tmpfs, dados já sumiram)." >&2
  fi

  if e2e_s3_healthy; then
    s3_up=1
  else
    echo "[worker] AVISO: gateway S3 fora do ar; pulando bucket $E2E_S3_BUCKET (tmpfs, dados já sumiram)." >&2
  fi

  if (( db_up == 1 )) && [[ "$owner" != "__FOREIGN__" ]]; then
    if (( s3_up == 1 )); then
      s3_bucket_remove_if_exists "$E2E_S3_BUCKET" || rc=1
    fi
    if (( exists == 1 )); then
      local drop_rc=0
      db_drop_owned || drop_rc=$?
      if (( drop_rc == 1 )); then
        rc=1
      fi
    fi
  elif (( db_up == 0 )) && (( s3_up == 1 )); then
    # Sem o banco não dá para provar posse pelo COMMENT; não toca no bucket.
    :
  fi

  remove_worker_markers
  echo "[worker] w$K encerrado."
  return "$rc"
}

case "$CMD" in
  up) run_up ;;
  down) run_down ;;
esac
