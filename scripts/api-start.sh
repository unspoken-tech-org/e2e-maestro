#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

TARGET_DIR=""
GIT_REF=""
TIMEOUT_SEC="${E2E_API_TIMEOUT_SEC:-120}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref)
      if [[ $# -lt 2 ]]; then echo "[api] --ref exige um valor (branch, tag ou commit)." >&2; exit 2; fi
      GIT_REF="$2"
      shift 2
      ;;
    --timeout)
      if [[ $# -lt 2 ]]; then echo "[api] --timeout exige um valor em segundos." >&2; exit 2; fi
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

PID_FILE="$RUNS_DIR/api.pid"
WORKTREE_FILE="$RUNS_DIR/api.worktree"
LOG_FILE="$RUNS_DIR/api.log"

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[api] já está rodando (pid=$(cat "$PID_FILE")). Rode api-stop.sh primeiro." >&2
  exit 1
fi

if port_in_use "$E2E_API_PORT"; then
  echo "[api] porta $E2E_API_PORT já está ocupada por outro processo." >&2
  exit 1
fi

cleanup_worktree() {
  if [[ -f "$WORKTREE_FILE" ]]; then
    local base_repo wt_dir
    base_repo="$(sed -n '1p' "$WORKTREE_FILE")"
    wt_dir="$(sed -n '2p' "$WORKTREE_FILE")"
    if [[ -n "$wt_dir" && -d "$wt_dir" ]]; then
      git -C "$base_repo" worktree remove --force "$wt_dir" 2>/dev/null || rm -rf "$wt_dir"
      echo "[api] worktree temporário removido ($wt_dir)." >&2
    fi
    rm -f "$WORKTREE_FILE"
  fi
}

# Worktree registrado por um start anterior que não passou pelo stop (crash,
# kill): remove a worktree de fato, não só o arquivo, antes de subir de novo.
cleanup_worktree

if [[ -n "$GIT_REF" ]]; then
  BASE_REPO="${TARGET_DIR:-$API_DIR}"
  SAFE_REF="${GIT_REF//[^a-zA-Z0-9._-]/_}"
  WT_DIR="$RUNS_DIR/worktrees/$SAFE_REF"
  mkdir -p "$RUNS_DIR/worktrees"
  if [[ -d "$WT_DIR" ]]; then
    git -C "$BASE_REPO" worktree remove --force "$WT_DIR" 2>/dev/null || rm -rf "$WT_DIR"
  fi
  echo "[api] criando worktree temporário para ref '$GIT_REF' em $WT_DIR..."
  git -C "$BASE_REPO" worktree add --detach "$WT_DIR" "$GIT_REF"
  TARGET_DIR="$WT_DIR"
  # Linha 3: SHA resolvido da ref (não o nome, que pode andar).
  printf '%s\n%s\n%s\n' "$BASE_REPO" "$WT_DIR" "$(git -C "$WT_DIR" rev-parse HEAD)" > "$WORKTREE_FILE"
else
  TARGET_DIR="${TARGET_DIR:-$API_DIR}"
fi


if [[ ! -x "$TARGET_DIR/gradlew" ]]; then
  echo "[api] gradlew não encontrado em: $TARGET_DIR" >&2
  cleanup_worktree
  exit 1
fi

# Origem exata desta API (todo modo, inclusive o posicional do stack-up.sh), para
# quem precisar religá-la no mesmo código (waha-group.sh). Linhas: modo (ref|dir),
# repo base, diretório de onde o bootRun roda, SHA do HEAD desse diretório (vazio
# fora do git: waha-group.sh recusa religar).
if [[ -n "$GIT_REF" ]]; then SRC_KIND=ref; SRC_BASE="$BASE_REPO"; else SRC_KIND=dir; SRC_BASE="$TARGET_DIR"; fi
printf '%s\n%s\n%s\n%s\n' "$SRC_KIND" "$SRC_BASE" "$(cd "$TARGET_DIR" && pwd -P)" \
  "$(git -C "$TARGET_DIR" rev-parse HEAD 2>/dev/null || true)" > "$RUNS_DIR/api.source"

if [[ "${WHATSAPP_PROVIDER:-noop}" == "waha" ]]; then
  echo "[api] WhatsApp: provider=waha base=${WAHA_BASE_URL:-<vazio>} sessao=${WAHA_SESSION:-default} notificacoes=${WHATSAPP_NOTIFICATIONS_ENABLED:-false}"
  if [[ -n "${WHATSAPP_DEV_REDIRECT_TO:-}" ]]; then
    echo "[api] trava de dev: todo envio e redirecionado para ${WHATSAPP_DEV_REDIRECT_TO}."
  elif [[ -n "${WHATSAPP_DEV_ALLOWLIST:-}" ]]; then
    echo "[api] trava de dev: allowlist ativa (${WHATSAPP_DEV_ALLOWLIST})."
  elif [[ "${E2E_WAHA_MODE:-}" == "real" ]]; then
    echo "[api] !!! ATENCAO: WAHA real SEM trava de dev; envios podem chegar a clientes reais." >&2
  fi
fi

# Marcador do WhatsApp com que esta API subiu ("waha <base-url>"); waha-group.sh o
# usa para saber se precisa religar a API apontando para o Fake WAHA do worker.
if [[ "${WHATSAPP_PROVIDER:-noop}" == "waha" && "${WHATSAPP_NOTIFICATIONS_ENABLED:-false}" == "true" ]]; then
  printf 'waha %s\n' "${WAHA_BASE_URL:-}" > "$RUNS_DIR/api.whatsapp"
else
  rm -f "$RUNS_DIR/api.whatsapp"
fi

# stack-up.sh --extra-origin exporta E2E_CORS_EXTRA_ORIGINS (CSV) para outras origens.
CORS_ORIGINS="http://localhost:${E2E_WEB_PORT},http://127.0.0.1:${E2E_WEB_PORT},http://localhost:3000,http://127.0.0.1:3000"
if [[ -n "${E2E_CORS_EXTRA_ORIGINS:-}" ]]; then
  CORS_ORIGINS+=",$E2E_CORS_EXTRA_ORIGINS"
  echo "[api] CORS extra: $E2E_CORS_EXTRA_ORIGINS"
fi

echo "[api] iniciando bootRun em $TARGET_DIR (porta $E2E_API_PORT, DB $E2E_DB_HOST:$E2E_DB_PORT)..."
: > "$LOG_FILE"

(
  cd "$TARGET_DIR"
  exec setsid env \
    SPRING_PROFILES_ACTIVE=local \
    SPRING_OUTPUT_ANSI_ENABLED=NEVER \
    SERVER_PORT="$E2E_API_PORT" \
    DB_HOST="$E2E_DB_HOST" \
    DB_PORT="$E2E_DB_PORT" \
    DB_DATABASE="$E2E_DB_NAME" \
    DB_USERNAME="$E2E_DB_USER" \
    DB_PASSWORD="$E2E_DB_PASSWORD" \
    CORS_ALLOWED_ORIGINS="$CORS_ORIGINS" \
    WHATSAPP_NOTIFICATIONS_ENABLED="${WHATSAPP_NOTIFICATIONS_ENABLED:-false}" \
    WHATSAPP_PROVIDER="${WHATSAPP_PROVIDER:-noop}" \
    WAHA_BASE_URL="${WAHA_BASE_URL:-}" \
    WAHA_SESSION="${WAHA_SESSION:-$E2E_WAHA_SESSION}" \
    WAHA_API_KEY="${WAHA_API_KEY:-}" \
    WHATSAPP_DEV_REDIRECT_TO="${WHATSAPP_DEV_REDIRECT_TO:-}" \
    WHATSAPP_DEV_ALLOWLIST="${WHATSAPP_DEV_ALLOWLIST:-}" \
    ./gradlew :apps:api:bootRun --no-daemon --console=plain
) >>"$LOG_FILE" 2>&1 &

API_PID=$!
echo "$API_PID" > "$PID_FILE"

HEALTH_URL="http://127.0.0.1:$E2E_API_PORT/actuator/health"
for i in $(seq 1 "$TIMEOUT_SEC"); do
  if ! kill -0 "$API_PID" 2>/dev/null; then
    echo "[api] processo encerrou prematuramente. Últimas linhas do log:" >&2
    tail -n 60 "$LOG_FILE" >&2
    rm -f "$PID_FILE"
    cleanup_worktree
    exit 1
  fi
  if curl -fsS "$HEALTH_URL" >/dev/null 2>&1; then
    echo "[api] pronta em $HEALTH_URL (${i}s, pid=$API_PID)."
    exit 0
  fi
  sleep 1
done

echo "[api] timeout após ${TIMEOUT_SEC}s aguardando $HEALTH_URL. Encerrando processo e exibindo log:" >&2
stop_process_group "$PID_FILE" "api" >&2
cleanup_worktree
tail -n 60 "$LOG_FILE" >&2
exit 1
