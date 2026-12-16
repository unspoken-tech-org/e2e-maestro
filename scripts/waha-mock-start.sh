#!/usr/bin/env bash
# Sobe o Fake WAHA local (scripts/waha-mock.py): imita a API do WAHA (sessões, QR e
# sendText) para os fluxos de WhatsApp automático sem depender de serviço externo.
#
# Uso:
#   bash workshop-e2e-stack/scripts/waha-mock-start.sh
#   bash workshop-e2e-stack/scripts/waha-mock-start.sh --port 3012 --session oficina
#   E2E_RUNS_DIR=.runs/w2 E2E_WAHA_PORT=3012 bash workshop-e2e-stack/scripts/waha-mock-start.sh
#
# Configuração (ambiente/.env): E2E_WAHA_HOST, E2E_WAHA_PORT (default 3010),
# E2E_WAHA_SESSION, E2E_WAHA_API_KEY (vazio desliga a validação de X-Api-Key),
# E2E_WAHA_PHONE, E2E_WAHA_PUSH_NAME, E2E_WAHA_START_STATUS.
# Estado por execução em $E2E_RUNS_DIR: waha.pid, waha.env, waha-mock.log,
# waha-messages.jsonl. Teardown: bash workshop-e2e-stack/scripts/waha-mock-stop.sh
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

HOST="$E2E_WAHA_HOST"
PORT="$E2E_WAHA_PORT"
SESSION_NAME="$E2E_WAHA_SESSION"
API_KEY="$E2E_WAHA_API_KEY"
TIMEOUT_SEC="${E2E_WAHA_TIMEOUT_SEC:-15}"
PORT_EXPLICIT=0

usage() {
  sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)
      [[ $# -ge 2 ]] || { echo "[waha] --port exige um valor (1..65535)." >&2; exit 2; }
      PORT="$2"
      PORT_EXPLICIT=1
      shift 2
      ;;
    --session)
      [[ $# -ge 2 ]] || { echo "[waha] --session exige um nome." >&2; exit 2; }
      SESSION_NAME="$2"
      shift 2
      ;;
    --api-key)
      [[ $# -ge 2 ]] || { echo "[waha] --api-key exige um valor (vazio desliga a validacao)." >&2; exit 2; }
      API_KEY="$2"
      shift 2
      ;;
    --timeout)
      [[ $# -ge 2 ]] || { echo "[waha] --timeout exige um valor em segundos." >&2; exit 2; }
      TIMEOUT_SEC="$2"
      shift 2
      ;;
    -h|--help) usage ;;
    *)
      echo "[waha] Flag desconhecida: $1" >&2
      usage
      ;;
  esac
done

if [[ ! "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1 || PORT > 65535 )); then
  echo "[waha] porta invalida: '$PORT' (use 1..65535)." >&2
  exit 2
fi
if [[ -z "$SESSION_NAME" ]]; then
  echo "[waha] sessao vazia; use --session <nome> ou E2E_WAHA_SESSION." >&2
  exit 2
fi

PID_FILE="$RUNS_DIR/waha.pid"
ENV_FILE="$RUNS_DIR/waha.env"
LOG_FILE="$RUNS_DIR/waha-mock.log"
MESSAGES_FILE="$RUNS_DIR/waha-messages.jsonl"

waha_healthy() {
  curl -fsS --max-time 2 "http://$HOST:$PORT/_mock/health" >/dev/null 2>&1
}

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  if waha_healthy; then
    echo "[waha] já está rodando e saudável em http://$HOST:$PORT (pid=$(cat "$PID_FILE"))."
    exit 0
  fi
  echo "[waha] pid $(cat "$PID_FILE") vivo, mas /_mock/health falhou em http://$HOST:$PORT." >&2
  echo "[waha]       Rode waha-mock-stop.sh antes de subir outra instância." >&2
  exit 1
fi
rm -f "$PID_FILE"

# Sem --port, a porta efêmera da sessão (ports.env) pode ter sido tomada por outra
# stack enquanto este Fake WAHA estava parado: realoca antes de subir (portless).
if (( PORT_EXPLICIT == 0 )) && [[ "$PORT" == "$E2E_WAHA_PORT" ]]; then
  if ! e2e_port_reserve E2E_WAHA_PORT waha; then
    echo "[waha] porta $PORT já está ocupada por outro processo." >&2
    exit 1
  fi
  PORT="$E2E_WAHA_PORT"
fi

if port_in_use "$PORT"; then
  echo "[waha] porta $PORT já está ocupada por outro processo." >&2
  exit 1
fi

echo "[waha] iniciando Fake WAHA em http://$HOST:$PORT (sessão $SESSION_NAME)..."
: > "$LOG_FILE"
: > "$MESSAGES_FILE"
{
  printf 'WAHA_HOST=%s\n' "$HOST"
  printf 'WAHA_PORT=%s\n' "$PORT"
  printf 'WAHA_SESSION=%q\n' "$SESSION_NAME"
  printf 'WAHA_STARTED_AT=%q\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "$ENV_FILE"

(
  exec setsid env \
    E2E_WAHA_HOST="$HOST" \
    E2E_WAHA_PORT="$PORT" \
    E2E_WAHA_SESSION="$SESSION_NAME" \
    E2E_WAHA_API_KEY="$API_KEY" \
    E2E_WAHA_PHONE="$E2E_WAHA_PHONE" \
    E2E_WAHA_PUSH_NAME="$E2E_WAHA_PUSH_NAME" \
    E2E_WAHA_MESSAGES_FILE="$MESSAGES_FILE" \
    python3 "$E2E_ROOT/scripts/waha-mock.py" --start-status "$E2E_WAHA_START_STATUS"
) >>"$LOG_FILE" 2>&1 &

WAHA_PID=$!
echo "$WAHA_PID" > "$PID_FILE"

DEADLINE=$((SECONDS + TIMEOUT_SEC))
while (( SECONDS < DEADLINE )); do
  if ! kill -0 "$WAHA_PID" 2>/dev/null; then
    echo "[waha] processo encerrou prematuramente. Últimas linhas do log:" >&2
    tail -n 40 "$LOG_FILE" >&2
    rm -f "$PID_FILE" "$ENV_FILE"
    exit 1
  fi
  if waha_healthy; then
    echo "[waha] pronto em http://$HOST:$PORT (sessão $SESSION_NAME, pid=$WAHA_PID)."
    # Rota da sessão: https://w<k>-waha.<sessão>.localhost -> Fake WAHA do worker. A API
    # continua falando com ele por loopback (WAHA_BASE_URL); a rota serve para inspeção.
    e2e_route_register "$E2E_WORKER" waha "$PORT" --upstream "http://$HOST:$PORT" || true
    echo "[waha] controle: POST /_mock/state, GET /_mock/messages, POST /_mock/reset."
    if [[ -z "$API_KEY" ]]; then
      echo "[waha] AVISO: X-Api-Key desligada (E2E_WAHA_API_KEY vazia)." >&2
    fi
    exit 0
  fi
  sleep 0.2
done

echo "[waha] timeout após ${TIMEOUT_SEC}s aguardando http://$HOST:$PORT/_mock/health. Encerrando..." >&2
stop_process_group "$PID_FILE" "waha" >&2
rm -f "$ENV_FILE"
tail -n 40 "$LOG_FILE" >&2
exit 1
