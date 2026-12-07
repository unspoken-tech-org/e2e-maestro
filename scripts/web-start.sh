#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

TARGET_DIR=""
GIT_REF=""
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
    --ref)
      if [[ $# -lt 2 || -z "$2" ]]; then echo "[web] --ref exige um valor (branch, tag ou commit)." >&2; exit 2; fi
      GIT_REF="$2"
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

PID_FILE="$RUNS_DIR/web.pid"
LOG_FILE="$RUNS_DIR/web.log"
WORKTREE_FILE="$RUNS_DIR/web.worktree"

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[web] já está rodando (pid=$(cat "$PID_FILE")). Rode web-stop.sh primeiro." >&2
  exit 1
fi

# Modo portless: porta efêmera desta stack (realocada se outra sessão tomou a antiga).
if ! e2e_port_reserve E2E_WEB_PORT web; then
  echo "[web] porta $E2E_WEB_PORT já está ocupada." >&2
  exit 1
fi

# Modo portless: garante o daemon do proxy no ar antes de resolver BASE_URL/WEB_URL.
if [[ "$E2E_PORTLESS" == 1 ]]; then
  e2e_portless_ensure_proxy || exit 1
fi

# Host de bind: no modo legado o default do Flutter (`localhost`); no portless a rota
# aponta para 127.0.0.1:<porta>, então o servidor precisa escutar ali de fato.
WEB_HOSTNAME="localhost"
[[ "$E2E_PORTLESS" == 1 ]] && WEB_HOSTNAME="127.0.0.1"
# BASE_URL do app: origem do PROXY do worker (AppConfig aceita https://) — o app fala
# com a API sempre pelo proxy de falhas, nunca direto.
BASE_URL="$(e2e_proxy_url)"
WEB_URL="$(e2e_web_url)"

# Uso: web-start.sh [--ref <ref>] [diretório]. Sem nada: FRONT_DIR do .env.
# --ref cria um worktree detached da ref (em $RUNS_DIR/worktrees/front-<ref>, prefixo
# para não colidir com o worktree da API na mesma ref) e roda o front de lá;
# web-stop.sh remove o worktree.
cleanup_worktree() {
  if [[ -f "$WORKTREE_FILE" ]]; then
    local base_repo wt_dir
    base_repo="$(sed -n '1p' "$WORKTREE_FILE")"
    wt_dir="$(sed -n '2p' "$WORKTREE_FILE")"
    if [[ -n "$wt_dir" && -d "$wt_dir" ]]; then
      git -C "$base_repo" worktree remove --force "$wt_dir" 2>/dev/null || rm -rf "$wt_dir"
      echo "[web] worktree temporário removido ($wt_dir)." >&2
    fi
    rm -f "$WORKTREE_FILE"
  fi
}

# Worktree registrado por um start anterior que não passou pelo stop (crash,
# kill): remove a worktree de fato, não só o arquivo, antes de subir de novo.
cleanup_worktree

if [[ -n "$GIT_REF" ]]; then
  BASE_REPO="${TARGET_DIR:-$FRONT_DIR}"
  SAFE_REF="${GIT_REF//[^a-zA-Z0-9._-]/_}"
  WT_DIR="$RUNS_DIR/worktrees/front-$SAFE_REF"
  mkdir -p "$RUNS_DIR/worktrees"
  if [[ -d "$WT_DIR" ]]; then
    git -C "$BASE_REPO" worktree remove --force "$WT_DIR" 2>/dev/null || rm -rf "$WT_DIR"
  fi
  echo "[web] criando worktree temporário para ref '$GIT_REF' em $WT_DIR..."
  git -C "$BASE_REPO" worktree add --detach "$WT_DIR" "$GIT_REF"
  TARGET_DIR="$WT_DIR"
  printf '%s\n%s\n' "$BASE_REPO" "$WT_DIR" > "$WORKTREE_FILE"
else
  TARGET_DIR="${TARGET_DIR:-$FRONT_DIR}"
fi


if [[ ! -f "$TARGET_DIR/pubspec.yaml" ]]; then
  echo "[web] pubspec.yaml não encontrado em: $TARGET_DIR" >&2
  cleanup_worktree
  exit 1
fi

DART_DEFINES=(
  "--dart-define=BASE_URL=$BASE_URL"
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
    cleanup_worktree
    exit 1
  fi
  DART_DEFINES+=("--dart-define=DEV_API_KEY=$KEY_TO_USE")
fi

echo "[web] iniciando Flutter Web em $TARGET_DIR (http://$WEB_HOSTNAME:$E2E_WEB_PORT -> proxy $BASE_URL, devKey=$USE_DEV_KEY)..."
: > "$LOG_FILE"

(
  cd "$TARGET_DIR"
  exec setsid flutter run \
    -d web-server \
    --web-hostname="$WEB_HOSTNAME" \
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
    cleanup_worktree
    exit 1
  fi
  if grep -q "is being served at" "$LOG_FILE" 2>/dev/null && curl -fsS "http://$WEB_HOSTNAME:$E2E_WEB_PORT" >/dev/null 2>&1; then
    # Rota da sessão: https://w<k>-web.<sessão>.localhost -> Flutter Web deste worker.
    # Host é reescrito para 127.0.0.1:<porta> (o que o dev server espera).
    e2e_route_register "$E2E_WORKER" web "$E2E_WEB_PORT" \
      --upstream "http://127.0.0.1:$E2E_WEB_PORT" || true
    if [[ "$E2E_PORTLESS" == 1 ]] && ! curl -fsS --max-time 10 "$WEB_URL" >/dev/null 2>&1; then
      echo "[web] AVISO: a rota $WEB_URL não respondeu; confira 'portless doctor' (CA confiável?) e 'portless list'." >&2
    fi
    echo "[web] pronto em http://$WEB_HOSTNAME:$E2E_WEB_PORT (${i}s, pid=$WEB_PID)."
    echo "[web] URL do Maestro: $WEB_URL (BASE_URL=$BASE_URL)"
    exit 0
  fi
  sleep 1
done

echo "[web] timeout após ${TIMEOUT_SEC}s aguardando servidor Flutter Web. Encerrando processo e exibindo log:" >&2
stop_process_group "$PID_FILE" "web" >&2
cleanup_worktree
tail -n 60 "$LOG_FILE" >&2
exit 1
