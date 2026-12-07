#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

PID_FILE="$RUNS_DIR/proxy.pid"
MODE_FILE="$RUNS_DIR/proxy.mode"
LOG_FILE="$RUNS_DIR/proxy.log"
TRACE_FILE="$RUNS_DIR/proxy-trace.jsonl"
STDERR_FILE="$RUNS_DIR/proxy.stderr.log"

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[proxy] já está rodando (pid=$(cat "$PID_FILE"))."
  exit 0
fi

# Modo portless: porta efêmera desta stack (realocada se outra sessão tomou a antiga).
if ! e2e_port_reserve E2E_PROXY_PORT proxy; then
  echo "[proxy] porta $E2E_PROXY_PORT já está ocupada." >&2
  exit 1
fi

# Modo portless: garante o proxy daemon no ar antes de resolver e2e_web_url (CORS).
if [[ "$E2E_PORTLESS" == 1 ]]; then
  e2e_portless_ensure_proxy || exit 1
fi

echo "pass" > "$MODE_FILE"
: > "$LOG_FILE"
: > "$TRACE_FILE"
: > "$STDERR_FILE"

(
  exec setsid env \
    E2E_PROXY_HOST=127.0.0.1 \
    E2E_PROXY_PORT="$E2E_PROXY_PORT" \
    E2E_API_HOST=127.0.0.1 \
    E2E_API_PORT="$E2E_API_PORT" \
    E2E_WEB_PORT="$E2E_WEB_PORT" \
    E2E_PROXY_EXTRA_ORIGINS="$(e2e_web_url)" \
    E2E_PROXY_MODE_FILE="$MODE_FILE" \
    E2E_PROXY_LOG_FILE="$LOG_FILE" \
    E2E_PROXY_TRACE_FILE="$TRACE_FILE" \
    python3 "$E2E_ROOT/scripts/proxy.py"
) >>"$STDERR_FILE" 2>&1 &

PROXY_PID=$!
echo "$PROXY_PID" > "$PID_FILE"

for _ in $(seq 1 20); do
  if port_in_use "$E2E_PROXY_PORT"; then
    # Rota da sessão: https://w<k>-proxy.<sessão>.localhost -> este proxy (HTTP local).
    # Host é reescrito para 127.0.0.1:<porta>: o proxy.py responde igual ao modo legado.
    e2e_route_register "$E2E_WORKER" proxy "$E2E_PROXY_PORT" \
      --upstream "http://127.0.0.1:$E2E_PROXY_PORT" || true
    echo "[proxy] pronto em http://127.0.0.1:$E2E_PROXY_PORT -> API :$E2E_API_PORT (modo=pass, pid=$PROXY_PID)."
    exit 0
  fi
  sleep 0.2
done

echo "[proxy] falhou ao subir. Encerrando processo e exibindo log:" >&2
stop_process_group "$PID_FILE" "proxy" >&2
cat "$STDERR_FILE" >&2
exit 1
