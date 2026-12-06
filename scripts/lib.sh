#!/usr/bin/env bash
set -euo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Variáveis de configuração *por execução*: o valor vindo do ambiente do chamador
# vence o `.env`. O `.env` é carregado com `set -a`, então sem isso ele sobrescreveria
# tudo e uma stack isolada (worker) não conseguiria trocar banco/portas/estado:
#   E2E_RUNS_DIR=.runs/w2 E2E_DB_NAME=workshop_db_w2 E2E_API_PORT=8095 \
#     bash e2e-maestro/scripts/api-start.sh
# API_DIR/FRONT_DIR também são overrides: stack-up.sh aponta ambos para as
# worktrees em .runs/worktrees (inclusive nos workers 2..N via workers-up.sh).
_E2E_OVERRIDE_VARS=(
  API_DIR FRONT_DIR
  E2E_VIEWPORT
  E2E_RUNS_DIR
  E2E_DB_HOST E2E_DB_PORT E2E_DB_NAME E2E_DB_USER E2E_DB_PASSWORD
  E2E_DB_ADMIN_NAME
  E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT
  E2E_API_TIMEOUT_SEC E2E_WEB_TIMEOUT_SEC E2E_WATCH_INTERVAL_SEC
  E2E_API_LOG_FILE E2E_ADMIN_API_KEY
  E2E_WAHA_HOST E2E_WAHA_PORT E2E_WAHA_SESSION E2E_WAHA_API_KEY
  E2E_WAHA_MODE E2E_WAHA_CONTAINER E2E_WAHA_IMAGE E2E_WAHA_VOLUME
  E2E_WAHA_TIMEOUT_SEC E2E_WAHA_PHONE E2E_WAHA_PUSH_NAME E2E_WAHA_START_STATUS
  E2E_STORAGE_NAMESPACE
  # WhatsApp da API: stack-up.sh exporta estes valores para a API e eles não
  # podem ser sobrescritos por um .env local ao sourcing deste arquivo.
  WHATSAPP_NOTIFICATIONS_ENABLED WHATSAPP_PROVIDER
  WAHA_BASE_URL WAHA_SESSION WAHA_API_KEY
  WHATSAPP_DEV_REDIRECT_TO WHATSAPP_DEV_ALLOWLIST
  E2E_CORS_EXTRA_ORIGINS
)
declare -A _CALLER_ENV=()
for _var in "${_E2E_OVERRIDE_VARS[@]}"; do
  if [[ -n "${!_var-}" ]]; then
    _CALLER_ENV["$_var"]="${!_var}"
  fi
done

if [[ -f "$E2E_ROOT/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$E2E_ROOT/.env"
  set +a
elif [[ -f "$E2E_ROOT/.env.example" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$E2E_ROOT/.env.example"
  set +a
fi

for _var in "${!_CALLER_ENV[@]}"; do
  # printf -v preserva o atributo de export (herdado do ambiente do chamador).
  printf -v "$_var" '%s' "${_CALLER_ENV[$_var]}"
done
unset _var _CALLER_ENV _E2E_OVERRIDE_VARS

# Diretório de estado por execução (pids, logs, trace do proxy, saída do Maestro).
# `E2E_RUNS_DIR` permite isolar workers (ex.: E2E_RUNS_DIR=.runs/w2); caminhos
# relativos são resolvidos a partir de $E2E_ROOT para não depender do CWD.
E2E_RUNS_DIR="${E2E_RUNS_DIR:-$E2E_ROOT/.runs}"
if [[ "$E2E_RUNS_DIR" != /* ]]; then
  E2E_RUNS_DIR="$E2E_ROOT/${E2E_RUNS_DIR#./}"
fi
RUNS_DIR="$E2E_RUNS_DIR"
mkdir -p "$RUNS_DIR"

E2E_DB_HOST="${E2E_DB_HOST:-127.0.0.1}"
E2E_DB_PORT="${E2E_DB_PORT:-5545}"
E2E_DB_NAME="${E2E_DB_NAME:-workshop_db}"
E2E_DB_USER="${E2E_DB_USER:-workshop_admin}"
E2E_DB_PASSWORD="${E2E_DB_PASSWORD:-pass}"
E2E_API_PORT="${E2E_API_PORT:-8085}"
E2E_PROXY_PORT="${E2E_PROXY_PORT:-8086}"
E2E_WEB_PORT="${E2E_WEB_PORT:-3000}"
# Fake WAHA (scripts/waha-mock.py): porta isolada das demais e chave sintética
# local. `E2E_WAHA_API_KEY=""` desliga a validação de X-Api-Key no mock.
E2E_WAHA_HOST="${E2E_WAHA_HOST:-127.0.0.1}"
E2E_WAHA_PORT="${E2E_WAHA_PORT:-3010}"
E2E_WAHA_SESSION="${E2E_WAHA_SESSION:-default}"
E2E_WAHA_API_KEY="${E2E_WAHA_API_KEY:-e2e-maestro-waha-key-synthetic}"
E2E_WAHA_PHONE="${E2E_WAHA_PHONE:-5511987654321}"
E2E_WAHA_PUSH_NAME="${E2E_WAHA_PUSH_NAME:-Oficina E2E}"
E2E_WAHA_START_STATUS="${E2E_WAHA_START_STATUS:-SCAN_QR_CODE}"
# WAHA real em Docker (scripts/waha-real-start.sh): mesma imagem + digest do
# apps/api/compose/{local,production}.yml do workshop_rest_api (engine NOWEB).
# O container fica restrito a 127.0.0.1 e usa uma chave sintética, nunca real.
E2E_WAHA_CONTAINER="${E2E_WAHA_CONTAINER:-e2e-maestro-waha}"
E2E_WAHA_IMAGE="${E2E_WAHA_IMAGE:-devlikeapro/waha:noweb-2026.11.1@sha256:64aa714ae0c25441e2e94f2bcc91ad2174656c5598d7861be4052c9fe5b53022}"
E2E_WAHA_VOLUME="${E2E_WAHA_VOLUME:-${E2E_WAHA_CONTAINER}-sessions}"
E2E_WAHA_TIMEOUT_SEC="${E2E_WAHA_TIMEOUT_SEC:-120}"
# Namespace do storage local do Flutter Web (por worker: e2e_maestro_w2, ...).
E2E_STORAGE_NAMESPACE="${E2E_STORAGE_NAMESPACE:-e2e_maestro}"
E2E_VIEWPORT="${E2E_VIEWPORT:-1920x1400}"

e2e_psql() {
  PGPASSWORD="$E2E_DB_PASSWORD" psql \
    -h "$E2E_DB_HOST" \
    -p "$E2E_DB_PORT" \
    -U "$E2E_DB_USER" \
    -d "$E2E_DB_NAME" \
    -v ON_ERROR_STOP=1 \
    "$@"
}

port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tln "sport = :$port" | tail -n +2 | grep -q .
  else
    python3 -c "import socket, sys; s=socket.socket(); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1])))==0 else 1)" "$port"
  fi
}

stop_process_group() {
  local pid_file="$1"
  local label="$2"
  if [[ ! -f "$pid_file" ]]; then
    echo "[$label] nenhum PID encontrado ($pid_file)."
    return 0
  fi
  local pid
  pid="$(cat "$pid_file")"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      if ! kill -0 "$pid" 2>/dev/null; then
        break
      fi
      sleep 0.25
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    echo "[$label] encerrado (pgid/pid=$pid)."
  else
    echo "[$label] processo já não estava rodando (pid=$pid)."
  fi
  rm -f "$pid_file"
}

wait_port_free() {
  local port="$1"
  local label="$2"
  for _ in $(seq 1 20); do
    if ! port_in_use "$port"; then
      return 0
    fi
    sleep 0.25
  done
  if port_in_use "$port"; then
    echo "[$label] AVISO: porta $port ainda está ocupada." >&2
  fi
}

# --- Ref da API / do front (api-start.sh --ref, web-start.sh --ref) ---------------
# api-start.sh/web-start.sh --ref gravam "$RUNS_DIR/<api|web>.worktree" (linha 1: repo
# base, linha 2: worktree detached, linha 3: SHA; a origem completa da API para religar
# fica em $RUNS_DIR/api.source). É a fonte da verdade sobre a ref em que o
# componente desta stack roda; api-stop.sh/web-stop.sh apagam o arquivo e o worktree.

# Repo base do componente (api -> API_DIR, web -> FRONT_DIR).
component_repo() {
  case "$1" in
    api) printf '%s\n' "${API_DIR:-}" ;;
    web) printf '%s\n' "${FRONT_DIR:-}" ;;
  esac
}

# Resolve <ref> em <repo> para um nome que `git worktree add --detach` aceita.
# Tenta a ref como veio e origin/<ref> (branch só remota). Quando as duas existem com
# SHAs diferentes (branch local atrasada ou adiantada), usa origin/<ref> e avisa no
# stderr: a matriz nunca roda código velho em silêncio. Imprime o nome resolvido;
# retorna 1 se nada resolver.
resolve_git_ref() {
  local ref="$1" repo="$2" local_sha remote_sha
  [[ -n "$repo" && -d "$repo" ]] || return 1
  local_sha="$(git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null || true)"
  remote_sha="$(git -C "$repo" rev-parse --verify --quiet "origin/${ref}^{commit}" 2>/dev/null || true)"
  if [[ -n "$local_sha" && -n "$remote_sha" && "$local_sha" != "$remote_sha" ]]; then
    echo "[ref] AVISO: '$ref' local (${local_sha:0:12}) difere de 'origin/$ref' (${remote_sha:0:12}) em $repo; usando origin/$ref." >&2
    printf 'origin/%s\n' "$ref"
  elif [[ -n "$local_sha" ]]; then
    printf '%s\n' "$ref"
  elif [[ -n "$remote_sha" ]]; then
    printf 'origin/%s\n' "$ref"
  else
    return 1
  fi
}

# SHA do commit de <ref> em <repo> (vazio se não resolver).
git_ref_sha() {
  git -C "$2" rev-parse --verify --quiet "${1}^{commit}" 2>/dev/null || true
}

# Imprime "<sha> <worktree>" do componente (api|web) desta stack ($RUNS_DIR) quando
# ele subiu com --ref; não imprime nada quando subiu sem ref.
component_running_ref() {
  local f="$RUNS_DIR/$1.worktree" wt sha
  [[ -f "$f" ]] || return 0
  wt="$(sed -n '2p' "$f")"
  [[ -n "$wt" && -d "$wt" ]] || return 0
  sha="$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)"
  [[ -n "$sha" ]] && printf '%s %s\n' "$sha" "$wt"
  return 0
}

# SHA em uso pelo componente: o do worktree (--ref) ou o HEAD do checkout padrão
# (api: API_DIR, web: FRONT_DIR). Imprime "<sha> <origem>".
component_sha() {
  local comp="$1" running repo sha
  running="$(component_running_ref "$comp")"
  if [[ -n "$running" ]]; then
    printf '%s worktree:%s\n' "${running%% *}" "$(basename "${running#* }")"
    return 0
  fi
  repo="$(component_repo "$comp")"
  # API_DIR/FRONT_DIR vazio ou inexistente: nada (o doctor mostra "indisponível").
  [[ -n "$repo" && -d "$repo" ]] || return 0
  sha="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
  [[ -n "$sha" ]] && printf '%s checkout:%s(%s)\n' "$sha" "$repo" "$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  return 0
}

# Confere se o componente (api|web) desta stack roda no commit <want_sha> (de <ref>).
# Retorna 1 com mensagem quando roda em outra ref ou sem ref.
check_component_ref() {
  local comp="$1" label="$2" ref="$3" want_sha="$4" running sha wt name
  name="API"; [[ "$comp" == web ]] && name="front"
  running="$(component_running_ref "$comp")"
  if [[ -z "$running" ]]; then
    echo "[ref] ERRO $label: $name no ar SEM --ref (checkout de $(component_repo "$comp")), mas foi pedido --ref '$ref' (${want_sha:0:12})." >&2
    return 1
  fi
  sha="${running%% *}"; wt="${running#* }"
  if [[ "$sha" != "$want_sha" ]]; then
    echo "[ref] ERRO $label: $name no ar em ${sha:0:12} (worktree ${wt##*/}), mas foi pedido --ref '$ref' (${want_sha:0:12})." >&2
    return 1
  fi
  echo "[ref] $label: $name já na ref '$ref' (${sha:0:12})."
}

# Versão do Flyway aplicada no banco desta stack (maior version com success).
flyway_version() {
  e2e_psql -tAc "SELECT COALESCE(MAX(version::int)::text, '') FROM flyway_schema_history WHERE success AND version ~ '^[0-9]+$';" 2>/dev/null || true
}

# Força o estado da sessão do Fake WAHA (POST /_mock/state). E2E_WAHA_START_STATUS
# sozinho não basta: a sessão do mock nasce inexistente (exists=false/STOPPED).
waha_mock_apply_status() {
  local status="$1"
  if curl -fsS --max-time 5 -X POST -H 'Content-Type: application/json' \
    -d "{\"status\":\"$status\"}" "http://$E2E_WAHA_HOST:$E2E_WAHA_PORT/_mock/state" >/dev/null; then
    echo "[waha] status da sessão aplicado: $status."
  else
    echo "[waha] ERRO: falha ao aplicar status $status em /_mock/state." >&2
    return 1
  fi
}
