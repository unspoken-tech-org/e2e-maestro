#!/usr/bin/env bash
# Encerra e remove o container WAHA real (scripts/waha-real-start.sh), liberando
# a porta e mantendo (por padrao) o volume de pareamento do WhatsApp.
#
# Uso:
#   bash workshop-e2e-stack/scripts/waha-real-stop.sh
#   bash workshop-e2e-stack/scripts/waha-real-stop.sh --wipe   # apaga o pareamento
#
# É seguro rodar sem o container ativo: apenas informa que ele nao existe.
# Sem --wipe, uma proxima subida reaproveita a sessao pareada (sem novo QR).
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

CONTAINER="$E2E_WAHA_CONTAINER"
VOLUME="$E2E_WAHA_VOLUME"
PORT="$E2E_WAHA_PORT"
WIPE=0
ENV_FILE="$RUNS_DIR/waha-real.env"

usage() {
  sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --wipe|--volumes)
      WIPE=1
      shift
      ;;
    -h|--help) usage ;;
    *)
      echo "[waha] Flag desconhecida: $1" >&2
      usage
      ;;
  esac
done

# O estado da execucao manda: o container pode ter sido criado com outra porta.
# Preserva valores herdados do stack-down.sh/stack.env quando waha-real.env
# nao existe mais (reset de estado, limpeza manual).
WAHA_CONTAINER="${WAHA_CONTAINER:-}"
WAHA_VOLUME="${WAHA_VOLUME:-}"
WAHA_PORT="${WAHA_PORT:-}"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi
CONTAINER="${WAHA_CONTAINER:-$CONTAINER}"
VOLUME="${WAHA_VOLUME:-$VOLUME}"
PORT="${WAHA_PORT:-$PORT}"

if ! command -v docker >/dev/null 2>&1; then
  echo "[waha] docker nao encontrado; nada para encerrar."
  rm -f "$ENV_FILE"
  exit 0
fi

if docker container inspect "$CONTAINER" >/dev/null 2>&1; then
  echo "[waha] encerrando container $CONTAINER (stop -t 30)..."
  if ! docker stop -t 30 "$CONTAINER" >/dev/null 2>&1; then
    echo "[waha] AVISO: docker stop falhou; removendo a forca." >&2
    docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  elif ! docker rm -f "$CONTAINER" >/dev/null 2>&1; then
    echo "[waha] AVISO: falha ao remover o container $CONTAINER." >&2
  fi
  echo "[waha] container removido."
else
  echo "[waha] container $CONTAINER ja nao existe."
fi

wait_port_free "$PORT" "waha"

if [[ "$WIPE" == "1" ]]; then
  if docker volume inspect "$VOLUME" >/dev/null 2>&1; then
    docker volume rm "$VOLUME" >/dev/null 2>&1 || true
    echo "[waha] volume de pareamento $VOLUME removido."
  else
    echo "[waha] volume de pareamento $VOLUME ja nao existe."
  fi
else
  echo "[waha] volume de pareamento $VOLUME preservado (use --wipe para apagar)."
fi

rm -f "$ENV_FILE"
