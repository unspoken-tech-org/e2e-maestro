#!/usr/bin/env bash
set -euo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNS_DIR="$E2E_ROOT/.runs"
mkdir -p "$RUNS_DIR"

_CALLER_E2E_VIEWPORT="${E2E_VIEWPORT-}"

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

if [[ -n "$_CALLER_E2E_VIEWPORT" ]]; then
  E2E_VIEWPORT="$_CALLER_E2E_VIEWPORT"
fi
unset _CALLER_E2E_VIEWPORT

E2E_DB_HOST="${E2E_DB_HOST:-127.0.0.1}"
E2E_DB_PORT="${E2E_DB_PORT:-5545}"
E2E_DB_NAME="${E2E_DB_NAME:-workshop_db}"
E2E_DB_USER="${E2E_DB_USER:-workshop_admin}"
E2E_DB_PASSWORD="${E2E_DB_PASSWORD:-pass}"
E2E_API_PORT="${E2E_API_PORT:-8085}"
E2E_PROXY_PORT="${E2E_PROXY_PORT:-8086}"
E2E_WEB_PORT="${E2E_WEB_PORT:-3000}"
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
