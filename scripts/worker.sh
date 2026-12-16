#!/usr/bin/env bash
# Sobe/derruba a stack isolada de UM worker do Patrol (WORKS-156).
# O worker usa o Postgres e o gateway S3 já no ar (db-up.sh), com banco
# workshop_db_w<k> e bucket e2e-photos-patrol-w<k> próprios. O estado fica em
# .runs/workers/w<k>/ e o ambiente resolvido em worker.env (carregue com source).
# O Fake WAHA não sobe aqui: use waha-group.sh up/down com worker.env carregado.
# Um sinal enviado só ao PID é tratado apenas quando o api-start.sh em andamento
# termina; o chamador deve sinalizar o grupo, ou esperar o up sair antes do down.
set -Eeuo pipefail

# Reprograma INT/TERM para o default (o worker pode ser chamado como `up &` sem job control).
if [[ "${_E2E_WORKER_SIGNAL_RESET:-0}" != "1" ]]; then
  exec env --default-signal=INT,TERM _E2E_WORKER_SIGNAL_RESET=1 bash "$0" "$@"
fi
unset _E2E_WORKER_SIGNAL_RESET

CMD="${1:-}"
K="${2:-}"
if [[ $# -ne 2 || ( "$CMD" != "up" && "$CMD" != "down" ) || ! "$K" =~ ^[1-3]$ ]]; then
  echo "[worker] Uso: worker.sh up|down <k> (k inteiro de 1 a 3; recebido: '${K:-}')." >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
E2E_ROOT_BASE="$(cd "$SCRIPT_DIR/.." && pwd -P)"
WORKER_DIR="$E2E_ROOT_BASE/.runs/workers/w$K"

WORKER_ENV_VARS=(
  E2E_WORKER E2E_RUNS_DIR E2E_DB_HOST E2E_DB_PORT E2E_DB_NAME E2E_DB_USER
  E2E_DB_PASSWORD E2E_S3_HOST E2E_S3_PORT E2E_S3_REGION E2E_S3_ACCESS_KEY
  E2E_S3_SECRET_KEY E2E_S3_BUCKET E2E_PHOTOS_STORAGE E2E_USE_PORTLESS
  E2E_PORTLESS E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
  E2E_WAHA_HOST E2E_WAHA_SESSION E2E_WAHA_API_KEY E2E_WAHA_PHONE
  E2E_WAHA_PUSH_NAME E2E_WAHA_START_STATUS E2E_WAHA_TIMEOUT_SEC
  SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE API_DIR
  WHATSAPP_PROVIDER WHATSAPP_NOTIFICATIONS_ENABLED
)

unset_prefix() {
  local _v
  while IFS= read -r _v; do
    [[ -n "$_v" ]] && unset "$_v"
  done < <(compgen -v "$1" 2>/dev/null || true)
}

# Nada de WhatsApp/portless/estado de outra stack herdado do chamador entra no worker.
sanitize_inherited_env() {
  local _v
  unset_prefix WHATSAPP_
  unset_prefix WAHA_
  for _v in $(compgen -v E2E_ 2>/dev/null || true); do
    case "$_v" in
      E2E_ROOT_BASE|E2E_DB_HOST|E2E_DB_PORT|E2E_DB_USER|E2E_DB_PASSWORD|E2E_S3_HOST|E2E_S3_PORT|E2E_S3_REGION|E2E_S3_ACCESS_KEY|E2E_S3_SECRET_KEY|E2E_API_TIMEOUT_SEC|E2E_API_MODE|E2E_API_JAR_CACHE_DIR|E2E_DB_SNAPSHOTS_DIR) ;;
      *) unset "$_v" ;;
    esac
  done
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
export E2E_ROOT="$E2E_ROOT_BASE"
RUNS_DIR="$WORKER_DIR"
WORKER_DIR="$E2E_RUNS_DIR"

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

resolve_api_dir() {
  local dir="${API_DIR:-}"
  if [[ -z "$dir" || ! -d "$dir" || ! -x "$dir/gradlew" ]]; then
    echo "[worker] ERRO: API_DIR inválido ou sem gradlew: ${dir:-<vazio>}" >&2
    return 1
  fi
  (cd "$dir" && pwd -P)
}

pick_worker_ports() {
  local base=$((18100 + (K - 1) * 100))
  local end=$((base + 99)) p found=0
  local -a picked=()
  while (( ${#picked[@]} < 4 )); do
    found=0
    for ((p = base; p <= end; p++)); do
      [[ " ${picked[*]} " == *" $p "* ]] && continue
      if ! port_in_use "$p"; then
        picked+=("$p")
        found=1
        break
      fi
    done
    if (( found == 0 )); then
      echo "[worker] ERRO: sem portas livres na faixa ${base}-${end} para o worker w$K." >&2
      return 1
    fi
  done
  read -r E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT <<<"${picked[*]}"
  export E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
}

protect_ancestors() {
  local p=$$ pp
  PROTECTED_PIDS=()
  while [[ "$p" =~ ^[0-9]+$ && "$p" -gt 0 ]]; do
    PROTECTED_PIDS+=("$p")
    [[ "$p" == "1" ]] && break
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

proc_worker_component() {
  local pid="$1" exe arg
  local -a argv=()
  pid_alive "$pid" || return 1
  mapfile -d '' -t argv 2>/dev/null <"/proc/$pid/cmdline" || return 1
  (( ${#argv[@]} > 0 )) || return 1
  exe="${argv[0]##*/}"
  case "$exe" in
    java) printf 'api\n'; return 0 ;;
    python|python3*)
      for arg in "${argv[@]:1}"; do
        [[ "$arg" == "$E2E_ROOT/scripts/proxy.py" ]] && { printf 'proxy\n'; return 0; }
        [[ "$arg" == "$E2E_ROOT/scripts/waha-mock.py" ]] && { printf 'waha\n'; return 0; }
      done
      ;;
  esac
  return 1
}

find_worker_pids() {
  local f pid
  while IFS= read -r f; do
    pid="${f#/proc/}"
    pid="${pid%/environ}"
    [[ " ${PROTECTED_PIDS[*]} " == *" $pid "* ]] && continue
    proc_worker_component "$pid" >/dev/null 2>&1 && printf '%s\n' "$pid"
  done < <(grep -lzxF "E2E_RUNS_DIR=$WORKER_DIR" /proc/[0-9]*/environ 2>/dev/null || true)
}

signal_worker_pids() {
  local sig="$1" pid pgid mypgid
  local -a pids=()
  mypgid="$(ps -o pgid= -p $$ 2>/dev/null | tr -d '[:space:]' || true)"
  mapfile -t pids < <(find_worker_pids || true)
  for pid in "${pids[@]}"; do
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "$pgid" && "$pgid" == "$pid" && "$pgid" != "$mypgid" ]]; then
      kill "-$sig" -- "-$pgid" 2>/dev/null || true
    else
      kill "-$sig" "$pid" 2>/dev/null || true
    fi
  done
}

stop_worker_processes() {
  protect_ancestors
  local -a pids=()
  mapfile -t pids < <(find_worker_pids || true)
  if (( ${#pids[@]} > 0 )); then
    echo "[worker] encerrando processos do worker w$K: ${pids[*]}"
    signal_worker_pids TERM
    for _ in $(seq 1 20); do
      mapfile -t pids < <(find_worker_pids || true)
      (( ${#pids[@]} == 0 )) && break
      sleep 0.25
    done
    if (( ${#pids[@]} > 0 )); then
      echo "[worker] SIGKILL nos processos restantes: ${pids[*]}" >&2
      signal_worker_pids KILL
    fi
  fi
  [[ -d "$RUNS_DIR" ]] && rm -f "$RUNS_DIR"/*.pid 2>/dev/null || true
  return 0
}

remove_worker_markers() {
  [[ -d "$RUNS_DIR" ]] || return 0
  rm -f "$RUNS_DIR"/worker.env "$RUNS_DIR"/api.whatsapp "$RUNS_DIR"/api.source \
    "$RUNS_DIR"/api.worktree "$RUNS_DIR"/waha-group.state \
    "$RUNS_DIR"/waha-group.lock "$RUNS_DIR"/waha.env "$RUNS_DIR"/proxy.mode \
    "$RUNS_DIR"/ports.env
  rm -f "$RUNS_DIR"/*.pid 2>/dev/null || true
}

# --- Postgres: posse serializada por advisory lock (janela CREATE/COMMENT) ----
db_owned_op() { # <inspect|claim|drop|drop_rollback>
  local action="$1" verb="remover" out rc=0
  case "$action" in
    claim) verb="preparar"; DB_TOUCHED=1 ;;
    inspect) verb="consultar" ;;
  esac
  out="$(db_admin -tAq -v dbname="$E2E_DB_NAME" -v dbuser="$E2E_DB_USER" \
    -v owner="$WORKER_DIR" -v action="$action" <<'SQL'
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
SELECT (:'action' = 'claim') AS do_claim \gset
SELECT (:'action' = 'inspect') AS do_inspect \gset
SELECT (:'action' = 'drop_rollback') AS allow_empty \gset
\if :do_inspect
\if :db_exists
\echo WORKER_DB_OWNER :db_owner
\else
\echo WORKER_DB_ABSENT
\endif
\elif :db_foreign
\echo WORKER_DB_FOREIGN :db_owner
\elif :do_claim
\if :db_exists
SELECT format('DROP DATABASE %I WITH (FORCE)', :'dbname') \gexec
\endif
CREATE DATABASE :"dbname" OWNER :"dbuser";
COMMENT ON DATABASE :"dbname" IS :'owner';
\echo WORKER_DB_CLAIMED
\elif :db_exists
SELECT (:'db_owner' = :'owner' OR (:'allow_empty' = 't' AND :'db_owner' = '')) AS can_drop \gset
\if :can_drop
SELECT format('DROP DATABASE %I WITH (FORCE)', :'dbname') \gexec
\echo WORKER_DB_DROPPED
\else
\echo WORKER_DB_KEPT
\endif
\else
\echo WORKER_DB_ABSENT
\endif
SELECT pg_advisory_unlock(hashtext('workshop-worker-db:' || :'dbname'));
SQL
)" || rc=$?
  if (( rc != 0 )); then
    echo "[worker] ERRO: falha ao $verb o banco $E2E_DB_NAME (Postgres respondeu erro/timeout)." >&2
    return 1
  fi
  if [[ "$action" == "inspect" ]]; then
    if grep -qx 'WORKER_DB_ABSENT' <<<"$out"; then
      printf 'ABSENT\n'
      return 0
    fi
    if grep -q '^WORKER_DB_OWNER ' <<<"$out"; then
      local line="${out#*WORKER_DB_OWNER }"
      line="${line%%$'\n'*}"
      printf 'OWNER\t%s\n' "$line"
      return 0
    fi
    echo "[worker] ERRO: resposta inválida ao consultar $E2E_DB_NAME." >&2
    return 1
  fi
  if grep -q '^WORKER_DB_FOREIGN ' <<<"$out"; then
    local owner="${out#*WORKER_DB_FOREIGN }"
    owner="${owner%%$'\n'*}"
    if [[ "$action" == "claim" ]]; then
      foreign_owner_error "$owner"
      return 1
    fi
    echo "[worker] AVISO: banco $E2E_DB_NAME pertence a $owner; não removendo." >&2
    return 2
  fi
  if grep -qx 'WORKER_DB_CLAIMED' <<<"$out"; then
    return 0
  fi
  if grep -qx 'WORKER_DB_DROPPED' <<<"$out"; then
    echo "[worker] banco $E2E_DB_NAME removido."
    return 0
  fi
  if grep -qx 'WORKER_DB_KEPT' <<<"$out"; then
    echo "[worker] AVISO: banco $E2E_DB_NAME sem dono; não removendo." >&2
    return 0
  fi
  if grep -qx 'WORKER_DB_ABSENT' <<<"$out"; then
    return 0
  fi
  echo "[worker] ERRO: resposta inválida do Postgres ao $verb $E2E_DB_NAME." >&2
  return 1
}

# --- S3: esvazia (página a página, chaves especiais) e só então remove --------
s3_bucket_empty() {
  local bucket="$1" tmp_xml tmp_keys code pages=0 del_rc=0 key
  tmp_xml="$(mktemp)"
  tmp_keys="$(mktemp)"
  while :; do
    pages=$((pages + 1))
    if (( pages > 1000 )); then
      echo "[worker] ERRO: listagem paginada do bucket '$bucket' não terminou." >&2
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    code="$(e2e_s3_curl GET "/$bucket?list-type=2&max-keys=1000&encoding-type=url" "$tmp_xml")"
    if [[ "$code" != "200" ]]; then
      echo "[worker] ERRO: listar bucket '$bucket' -> HTTP ${code:-<sem resposta>}." >&2
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    if ! python3 - "$tmp_xml" >"$tmp_keys" <<'PY'
import sys
import urllib.parse
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
ns = {"s": "http://s3.amazonaws.com/doc/2006-03-01/"}
for item in root.findall("s:Contents", ns):
    key = item.findtext("s:Key", default="", namespaces=ns)
    print(urllib.parse.quote(urllib.parse.unquote_plus(key), safe="/"))
PY
    then
      echo "[worker] ERRO: resposta de listagem inválida do bucket '$bucket'." >&2
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    [[ -s "$tmp_keys" ]] || break
    del_rc=0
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
    (( del_rc == 0 )) || break
  done
  rm -f "$tmp_xml" "$tmp_keys"
  return "$del_rc"
}

s3_bucket_remove_if_exists() {
  local bucket="$1" code
  code="$(e2e_s3_curl HEAD "/$bucket")"
  case "$code" in
    404)
      echo "[worker] bucket '$bucket' já ausente."
      return 0
      ;;
    200) ;;
    *)
      echo "[worker] ERRO: consultar bucket '$bucket' -> HTTP ${code:-<sem resposta>}." >&2
      return 1
      ;;
  esac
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
  s3_bucket_remove_if_exists "$E2E_S3_BUCKET" || return 1
  bash "$E2E_ROOT/scripts/s3-bucket.sh" "$E2E_S3_BUCKET" >/dev/null
}

cleanup_down_db_bucket() {
  local out owner="" rc=0
  if ! db_available; then
    echo "[worker] AVISO: Postgres fora do ar; pulando banco/bucket (tmpfs, dados já sumiram)." >&2
    return 0
  fi
  if ! out="$(db_owned_op inspect 2>/dev/null)"; then
    echo "[worker] AVISO: não foi possível consultar o banco $E2E_DB_NAME; preservando banco e bucket." >&2
    return 0
  fi
  if [[ "$out" == "ABSENT" ]]; then
    echo "[worker] banco $E2E_DB_NAME não existe; bucket não é tocado."
    return 0
  fi
  if [[ "$out" != OWNER$'\t'* ]]; then
    echo "[worker] AVISO: resposta inesperada ao consultar $E2E_DB_NAME; preservando banco e bucket." >&2
    return 0
  fi
  owner="${out#OWNER$'\t'}"
  if [[ "$owner" != "$WORKER_DIR" ]]; then
    if [[ -z "$owner" ]]; then
      echo "[worker] AVISO: banco $E2E_DB_NAME sem dono; ignorando banco e bucket." >&2
    else
      echo "[worker] AVISO: banco $E2E_DB_NAME pertence a $owner; ignorando banco e bucket." >&2
    fi
    return 0
  fi
  if ! e2e_s3_healthy; then
    echo "[worker] AVISO: gateway S3 fora do ar; banco $E2E_DB_NAME mantido para repetir o down." >&2
    return 0
  fi
  if ! s3_bucket_remove_if_exists "$E2E_S3_BUCKET"; then
    echo "[worker] ERRO: falha ao remover bucket $E2E_S3_BUCKET; banco $E2E_DB_NAME mantido." >&2
    return 1
  fi
  db_owned_op drop || rc=$?
  (( rc == 1 )) && return 1
  return 0
}

cleanup_rollback_db_bucket() {
  local out owner=""
  db_available || return 0
  out="$(db_owned_op inspect 2>/dev/null)" || return 0
  [[ "$out" == OWNER$'\t'* ]] || return 0
  owner="${out#OWNER$'\t'}"
  if [[ "$owner" == "$WORKER_DIR" ]]; then
    e2e_s3_healthy || return 0
    s3_bucket_remove_if_exists "$E2E_S3_BUCKET" || return 0
    db_owned_op drop >/dev/null 2>&1 || true
  elif [[ -z "$owner" && "$DB_TOUCHED" == "1" ]]; then
    db_owned_op drop_rollback >/dev/null 2>&1 || true
  fi
  return 0
}

export_worker_env() {
  local _v
  unset_prefix WHATSAPP_
  unset_prefix WAHA_
  unset E2E_API_LOG_FILE E2E_CORS_EXTRA_ORIGINS E2E_ADMIN_API_KEY
  export WHATSAPP_PROVIDER=noop WHATSAPP_NOTIFICATIONS_ENABLED=false
  export SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE=10
  for _v in "${WORKER_ENV_VARS[@]}"; do
    export "${_v?}"
  done
}

write_worker_env() {
  local tmp="$RUNS_DIR/worker.env.tmp.$$" _v
  mkdir -p "$RUNS_DIR"
  (
    umask 077
    {
      printf '# Worker w%s — gerado por scripts/worker.sh em %s\n' "$K" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
      cat <<'EOF'
# Remove WhatsApp/WAHA/portless herdados do chamador antes de exportar o worker.
while IFS= read -r _worker_var; do
  [[ -n "$_worker_var" ]] && unset "$_worker_var"
done < <(compgen -v WHATSAPP_ 2>/dev/null || true)
while IFS= read -r _worker_var; do
  [[ -n "$_worker_var" ]] && unset "$_worker_var"
done < <(compgen -v WAHA_ 2>/dev/null || true)
unset _worker_var
unset E2E_API_LOG_FILE E2E_CORS_EXTRA_ORIGINS E2E_ADMIN_API_KEY
EOF
      for _v in "${WORKER_ENV_VARS[@]}"; do
        printf 'export %s=%q\n' "$_v" "${!_v}"
      done
    } >"$tmp"
  )
  mv -f "$tmp" "$RUNS_DIR/worker.env"
}

rollback_up() {
  local rc="${1:-1}"
  [[ "$ROLLBACK_DONE" == "1" ]] && exit "$rc"
  ROLLBACK_DONE=1
  trap - ERR
  trap '' INT TERM PIPE
  set +e
  echo "[worker] ERRO/INTERROMPIDO durante o up do w$K (exit=$rc); desfazendo..." >&2
  stop_worker_processes || true
  cleanup_rollback_db_bucket || true
  remove_worker_markers || true
  echo "[worker] rollback do w$K concluído." >&2
  exit "$rc"
}

run_up() {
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
  API_DIR="$(resolve_api_dir)" || exit 1
  trap 'rollback_up $?' ERR
  trap 'rollback_up 130' INT
  trap 'rollback_up 143' TERM

  mkdir -p "$RUNS_DIR"
  stop_worker_processes
  remove_worker_markers
  rm -f "$RUNS_DIR"/{api.log,api-build.log,proxy.log,proxy-trace.jsonl,proxy.stderr.log,waha-mock.log,waha-messages.jsonl}
  pick_worker_ports
  export_worker_env
  if ! db_owned_op claim; then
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
  trap - ERR INT TERM
  echo "[worker] w$K no ar: API http://127.0.0.1:$E2E_API_PORT, proxy http://127.0.0.1:$E2E_PROXY_PORT, DB $E2E_DB_NAME, bucket $E2E_S3_BUCKET."
  echo "[worker] estado: $RUNS_DIR/worker.env"
  exit 0
}

run_down() {
  local rc=0
  trap - ERR
  trap '' INT TERM PIPE
  set +e
  stop_worker_processes || true
  cleanup_down_db_bucket
  rc=$?
  if (( rc == 0 )); then
    remove_worker_markers
  fi
  echo "[worker] w$K encerrado."
  return "$rc"
}

case "$CMD" in
  up) run_up ;;
  down) run_down ;;
esac
