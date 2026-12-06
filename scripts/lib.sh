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
