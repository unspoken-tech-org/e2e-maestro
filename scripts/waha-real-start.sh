#!/usr/bin/env bash
# Sobe o WAHA real em Docker (mesma imagem/engine do workshop_rest_api) para o
# smoke manual de WhatsApp no Flutter Web local.
#
# Uso:
#   bash workshop-e2e-stack/scripts/waha-real-start.sh
#   bash workshop-e2e-stack/scripts/waha-real-start.sh --port 3012 --session oficina
#   bash workshop-e2e-stack/scripts/waha-real-start.sh --reset-sessions
#   E2E_RUNS_DIR=.runs/w2 bash workshop-e2e-stack/scripts/waha-real-start.sh
#
# Configuração (ambiente/.env): E2E_WAHA_CONTAINER (workshop-e2e-stack-waha),
# E2E_WAHA_IMAGE, E2E_WAHA_PORT (3010), E2E_WAHA_SESSION (default),
# E2E_WAHA_API_KEY (chave sintética; NUNCA use uma chave real),
# E2E_WAHA_TIMEOUT_SEC (120) e E2E_WAHA_VOLUME.
# O container publica somente 127.0.0.1:<porta>. O pareamento fica no volume
# (sobrevive a stop/start); use --reset-sessions para apagar o pareamento.
# Estado em $E2E_RUNS_DIR/waha-real.env. Teardown: waha-real-stop.sh
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

# Bind fixo no loopback: o WAHA real nunca deve aceitar conexões da rede externa.
HOST="127.0.0.1"
PORT="$E2E_WAHA_PORT"
SESSION_NAME="$E2E_WAHA_SESSION"
API_KEY="$E2E_WAHA_API_KEY"
CONTAINER="$E2E_WAHA_CONTAINER"
IMAGE="$E2E_WAHA_IMAGE"
VOLUME="$E2E_WAHA_VOLUME"
TIMEOUT_SEC="$E2E_WAHA_TIMEOUT_SEC"
RESET_SESSIONS=0

usage() {
  sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port)
      [[ $# -ge 2 ]] || { echo "[waha] --port exige um valor (1..65535)." >&2; exit 2; }
      PORT="$2"
      shift 2
      ;;
    --session)
      [[ $# -ge 2 ]] || { echo "[waha] --session exige um nome." >&2; exit 2; }
      SESSION_NAME="$2"
      shift 2
      ;;
    --reset-sessions)
      RESET_SESSIONS=1
      shift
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
if [[ ! "$SESSION_NAME" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "[waha] sessao invalida: '$SESSION_NAME' (use letras, numeros, '.', '_' ou '-')." >&2
  exit 2
fi
if [[ ! "$CONTAINER" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
  echo "[waha] nome de container invalido: '$CONTAINER' (veja E2E_WAHA_CONTAINER)." >&2
  exit 2
fi
if [[ -z "$API_KEY" || ${#API_KEY} -lt 8 || "$API_KEY" == *[[:space:]]* ]]; then
  echo "[waha] E2E_WAHA_API_KEY ausente/curta (min. 8) ou com espacos." >&2
  echo "[waha]       Use a chave sintetica do .env.example, nunca uma chave real." >&2
  exit 2
fi
if [[ ! "$TIMEOUT_SEC" =~ ^[0-9]+$ ]] || (( TIMEOUT_SEC < 5 )); then
  echo "[waha] timeout invalido: '$TIMEOUT_SEC' (use segundos >= 5)." >&2
  exit 2
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "[waha] docker nao encontrado no PATH; instale/ative o Docker para usar --waha real." >&2
  exit 1
fi
if ! docker info >/dev/null 2>&1; then
  echo "[waha] daemon do Docker indisponivel (docker info falhou)." >&2
  exit 1
fi

ENV_FILE="$RUNS_DIR/waha-real.env"
PID_FILE="$RUNS_DIR/waha.pid"

container_exists() {
  docker container inspect "$CONTAINER" >/dev/null 2>&1
}

container_running() {
  [[ "$(docker container inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null || true)" == "true" ]]
}

waha_healthy() {
  curl -fsS --max-time 2 "http://$HOST:$PORT/ping" >/dev/null 2>&1
}

container_port() {
  docker port "$CONTAINER" 3000/tcp 2>/dev/null | head -n1 | sed 's/.*://'
}

dump_logs() {
  echo "[waha] ultimas linhas do container $CONTAINER:" >&2
  docker logs --tail 60 "$CONTAINER" 2>&1 >&2 || true
}

write_env_file() {
  local created
  created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  {
    printf 'WAHA_MODE=real\n'
    printf 'WAHA_CONTAINER=%q\n' "$CONTAINER"
    printf 'WAHA_IMAGE=%q\n' "$IMAGE"
    printf 'WAHA_VOLUME=%q\n' "$VOLUME"
    printf 'WAHA_HOST=%s\n' "$HOST"
    printf 'WAHA_PORT=%s\n' "$PORT"
    printf 'WAHA_BASE_URL=%q\n' "http://$HOST:$PORT"
    printf 'WAHA_SESSION=%q\n' "$SESSION_NAME"
    printf 'WAHA_STARTED_AT=%q\n' "$created"
  } >"$ENV_FILE"
}

wait_health() {
  local deadline=$((SECONDS + TIMEOUT_SEC)) mapped
  while (( SECONDS < deadline )); do
    if ! container_running; then
      echo "[waha] container $CONTAINER parou durante o boot. Logs:" >&2
      dump_logs
      return 1
    fi
    if waha_healthy; then
      return 0
    fi
    mapped="$(container_port)"
    if [[ -n "$mapped" && "$mapped" != "$PORT" ]]; then
      echo "[waha] container $CONTAINER publica na porta $mapped, nao em $PORT." >&2
      echo "[waha]       Rode waha-real-stop.sh e suba de novo com a porta desejada." >&2
      return 1
    fi
    sleep 1
  done
  echo "[waha] timeout de ${TIMEOUT_SEC}s aguardando http://$HOST:$PORT/ping." >&2
  dump_logs
  return 1
}

# Reaproveita um container já saudável (start idempotente). Se ele existe mas
# está parado (ou se --reset-sessions pediu um pareamento novo), é recriado para
# aplicar porta/sessão/chave atuais.
if container_exists; then
  if container_running && [[ "$RESET_SESSIONS" != "1" ]]; then
    if wait_health; then
      write_env_file
      echo "[waha] ja esta rodando e saudavel em http://$HOST:$PORT (container $CONTAINER)."
      echo "[waha] sessao $SESSION_NAME; QR em Configuracoes > Mensagens no Flutter Web."
      echo "[waha] para trocar sessao/chave, rode waha-real-stop.sh antes de subir de novo."
      exit 0
    fi
    echo "[waha] container $CONTAINER existe e nao respondeu ao healthcheck." >&2
    echo "[waha]       Rode waha-real-stop.sh antes de subir outra instancia." >&2
    exit 1
  fi
  if container_running; then
    echo "[waha] --reset-sessions: parando o container $CONTAINER em execucao..."
    docker stop -t 30 "$CONTAINER" >/dev/null 2>&1 || true
  else
    echo "[waha] removendo container parado $CONTAINER para recriar com a configuracao atual..."
  fi
  docker rm -f "$CONTAINER" >/dev/null
fi

wait_port_free "$PORT" "waha"

if [[ "$RESET_SESSIONS" == "1" ]]; then
  echo "[waha] apagando o volume de pareamento $VOLUME (--reset-sessions)..."
  docker volume rm "$VOLUME" >/dev/null 2>&1 || true
fi

if port_in_use "$PORT"; then
  echo "[waha] porta $PORT ja esta ocupada por outro processo (nao e o container $CONTAINER)." >&2
  echo "[waha]       Derrube o processo ou use --port <outra porta>." >&2
  exit 1
fi

# O PID file do Fake WAHA nao vale para o container: remova um eventual resto
# para o stack-procs.sh nao listar um processo morto como se fosse o WAHA real.
rm -f "$PID_FILE"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "[waha] imagem $IMAGE nao esta local; baixando (pode levar alguns minutos)..."
  docker pull "$IMAGE"
fi

docker volume create "$VOLUME" >/dev/null

echo "[waha] iniciando WAHA real (container $CONTAINER, $HOST:$PORT -> :3000, sessao $SESSION_NAME)..."
CID="$(docker run -d \
  --name "$CONTAINER" \
  --label workshop-e2e-stack.component=waha \
  --label workshop-e2e-stack.real=true \
  -p "$HOST:$PORT:3000" \
  -e WHATSAPP_API_KEY="$API_KEY" \
  -e WHATSAPP_DEFAULT_ENGINE=NOWEB \
  -e WHATSAPP_START_SESSION="$SESSION_NAME" \
  -e WAHA_PRINT_QR=False \
  -e WAHA_DASHBOARD_ENABLED=false \
  -e WHATSAPP_SWAGGER_ENABLED=false \
  -e TZ=America/Sao_Paulo \
  --stop-timeout 30 \
  -v "$VOLUME:/app/.sessions" \
  "$IMAGE")"

if ! wait_health; then
  echo "[waha] removendo o container que nao ficou saudavel..." >&2
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -f "$ENV_FILE"
  exit 1
fi

write_env_file
echo "[waha] pronto em http://$HOST:$PORT (container ${CID:0:12}, sessao $SESSION_NAME)."
echo "[waha] pareamento: Flutter Web > Configuracoes > Mensagens > Conectar WhatsApp."
echo "[waha] logs: docker logs -f $CONTAINER | teardown: bash $E2E_ROOT/scripts/waha-real-stop.sh"
