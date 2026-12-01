#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

TARGET_DIR=""
USE_DEV_KEY="true"
CUSTOM_API_KEY=""
RESET_STORAGE="true"
TIMEOUT_SEC="${E2E_WEB_TIMEOUT_SEC:-120}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-dev-key)
      USE_DEV_KEY="false"
      shift
      ;;
    --dev-key)
      if [[ $# -lt 2 ]]; then echo "[web] --dev-key exige um valor." >&2; exit 2; fi
      USE_DEV_KEY="true"
      CUSTOM_API_KEY="$2"
      shift 2
      ;;
    --keep-storage)
      RESET_STORAGE="false"
      shift
      ;;
    --timeout)
      if [[ $# -lt 2 ]]; then echo "[web] --timeout exige um valor em segundos." >&2; exit 2; fi
      TIMEOUT_SEC="$2"
      shift 2
      ;;
    -*)
      echo "Flag desconhecida: $1" >&2
      exit 1
      ;;
    *)
      TARGET_DIR="$1"
      shift
      ;;
  esac
done

TARGET_DIR="${TARGET_DIR:-$FRONT_DIR}"
PID_FILE="$RUNS_DIR/web.pid"
LOG_FILE="$RUNS_DIR/web.log"

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[web] já está rodando (pid=$(cat "$PID_FILE")). Rode web-stop.sh primeiro." >&2
  exit 1
fi

if port_in_use "$E2E_WEB_PORT"; then
  echo "[web] porta $E2E_WEB_PORT já está ocupada." >&2
  exit 1
fi

DART_DEFINES=(
  "--dart-define=BASE_URL=http://127.0.0.1:$E2E_PROXY_PORT"
  "--dart-define=STORAGE_NAMESPACE=$E2E_STORAGE_NAMESPACE"
  "--dart-define=RESET_STORAGE=$RESET_STORAGE"
  # Sem isso o Flutter Web não materializa a árvore DOM de semântica e os
  # seletores `id:` do Maestro ficam invisíveis. Fica fora do boot normal
  # porque forçar a semântica no debug causa um blur espúrio nos campos de
  # texto quando um overlay de sugestões aparece.
  "--dart-define=WEB_SEMANTICS=true"
)

if [[ "$USE_DEV_KEY" == "true" ]]; then
  KEY_TO_USE="${CUSTOM_API_KEY:-${E2E_ADMIN_API_KEY:-}}"
  if [[ -z "$KEY_TO_USE" ]]; then
    echo "[web] E2E_ADMIN_API_KEY não definido em .env (use --no-dev-key ou configure .env)." >&2
    exit 1
  fi
  DART_DEFINES+=("--dart-define=DEV_API_KEY=$KEY_TO_USE")
fi

echo "[web] iniciando Flutter Web em $TARGET_DIR (http://localhost:$E2E_WEB_PORT -> proxy :$E2E_PROXY_PORT, devKey=$USE_DEV_KEY)..."
: > "$LOG_FILE"

(
  cd "$TARGET_DIR"
  exec setsid flutter run \
    -d web-server \
    --web-hostname=localhost \
    --web-port="$E2E_WEB_PORT" \
    "${DART_DEFINES[@]}"
) >>"$LOG_FILE" 2>&1 &

WEB_PID=$!
echo "$WEB_PID" > "$PID_FILE"

for i in $(seq 1 "$TIMEOUT_SEC"); do
  if ! kill -0 "$WEB_PID" 2>/dev/null; then
    echo "[web] processo encerrou prematuramente. Últimas linhas do log:" >&2
    tail -n 60 "$LOG_FILE" >&2
    rm -f "$PID_FILE"
    exit 1
  fi
  if grep -q "is being served at" "$LOG_FILE" 2>/dev/null && curl -fsS "http://localhost:$E2E_WEB_PORT" >/dev/null 2>&1; then
    echo "[web] pronto em http://localhost:$E2E_WEB_PORT (${i}s, pid=$WEB_PID)."
    exit 0
  fi
  sleep 1
done

echo "[web] timeout após ${TIMEOUT_SEC}s aguardando servidor Flutter Web. Encerrando processo e exibindo log:" >&2
stop_process_group "$PID_FILE" "web" >&2
tail -n 60 "$LOG_FILE" >&2
exit 1
