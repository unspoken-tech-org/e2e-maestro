#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

TARGET_DIR=""
GIT_REF=""
USE_DEV_KEY="true"
CUSTOM_API_KEY=""
RESET_STORAGE="true"
TIMEOUT_SEC="${E2E_WEB_TIMEOUT_SEC:-120}"
PRINT_CACHE_KEY=false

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
    --print-cache-key)
      PRINT_CACHE_KEY=true
      shift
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

# --- Modo do Flutter Web (WORKS-68) --------------------------------------------
# `profile` (default): UM `flutter build web --profile` por SHA do front, cacheado em
# disco e servido por worker pelo `scripts/web-server.py`. O build NÃO recebe
# --dart-define de BASE_URL/DEV_API_KEY/STORAGE_NAMESPACE/RESET_STORAGE: esses valores
# chegam por `window.__E2E_CONFIG__`, injetado no index.html em memória — é isso que
# deixa `--no-dev-key`, `--keep-storage` e o proxy de cada worker usarem o MESMO build.
# `dev`: caminho legado, `flutter run -d web-server` por worker (compila a cada boot).
WEB_MODE="${E2E_WEB_MODE:-profile}"
case "$WEB_MODE" in
  profile|dev) ;;
  *)
    echo "[web] ERRO: E2E_WEB_MODE inválido ('$WEB_MODE'); use profile (default, build cacheado por SHA) ou dev (flutter run -d web-server)." >&2
    exit 2
    ;;
esac
WEB_BUILD_CACHE_DIR="${E2E_WEB_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/web-builds}"
WEB_SERVER="$E2E_ROOT/scripts/web-server.py"
BUILD_LOG="$RUNS_DIR/web-build.log"

PID_FILE="$RUNS_DIR/web.pid"
LOG_FILE="$RUNS_DIR/web.log"
WORKTREE_FILE="$RUNS_DIR/web.worktree"
# Config de runtime injetado no index.html (0600): nunca aparece em argv/ps nem no log.
RUNTIME_CONFIG_FILE="$RUNS_DIR/web.runtime-config.json"

# Chave do build web: SHA do checkout/worktree; com alterações locais, também o hash de
# `git status --porcelain` + `git diff` + `git diff --cached` (untracked não ignorado sai
# em `status --porcelain`, então um arquivo novo invalida o cache). Mesmo contrato do
# bootJar de api-start.sh. Um worktree detached criado por `--ref` é sempre limpo e,
# portanto, a chave dele é o SHA resolvido da ref. Sem git, não há chave.
web_build_cache_key() {
  local dir="$1" sha dirty
  sha="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
  if [[ -z "$sha" ]]; then
    return 1
  fi
  if [[ -n "$(git -C "$dir" status --porcelain 2>/dev/null || true)" ]]; then
    dirty="$({ git -C "$dir" status --porcelain
      git -C "$dir" diff
      git -C "$dir" diff --cached
    } 2>/dev/null | sha256sum | cut -c1-12)"
    printf '%s-dirty%s\n' "$sha" "$dirty"
  else
    printf '%s\n' "$sha"
  fi
}

# Imprime o diretório do build em cache, construindo-o em cache miss. O build roda sob
# `flock` (chave) e só aparece no cache por `mv` atômico: workers paralelos no mesmo SHA
# nunca constroem duas vezes nem servem um bundle incompleto.
web_ensure_build() {
  local dir="$1" key="$2" cached lock tmp
  cached="$WEB_BUILD_CACHE_DIR/$key"
  if [[ -f "$cached/index.html" ]]; then
    echo "[web] build web em cache: $cached" >&2
    printf '%s\n' "$cached"
    return 0
  fi
  mkdir -p "$WEB_BUILD_CACHE_DIR"
  lock="$WEB_BUILD_CACHE_DIR/.build-$key.lock"
  (
    flock -x 9 || { echo "[web] ERRO: falha ao obter lock ($lock)." >&2; exit 1; }
    if [[ -f "$cached/index.html" ]]; then
      echo "[web] build web em cache (outro worker construiu): $cached" >&2
      printf '%s\n' "$cached"
      exit 0
    fi
    echo "[web] cache miss ($key): flutter build web --profile em $dir (log: $BUILD_LOG)..." >&2
    # Build anterior do próprio checkout: remove para não servir resto de outra ref.
    rm -rf "$dir/build/web"
    # `--profile` roda `pub get` sozinho quando falta `.dart_tool` (worktree nova); base
    # href default (`/`) já é o certo, porque o servidor estático serve na raiz.
    if ! ( cd "$dir" && flutter build web --profile ) >"$BUILD_LOG" 2>&1; then
      echo "[web] ERRO: flutter build web --profile falhou. Últimas linhas de $BUILD_LOG:" >&2
      tail -n 40 "$BUILD_LOG" >&2
      exit 1
    fi
    if [[ ! -f "$dir/build/web/index.html" ]]; then
      echo "[web] ERRO: flutter build web não gerou $dir/build/web/index.html." >&2
      exit 1
    fi
    # Publicação atômica: copia para um .tmp no MESMO filesystem do cache e renomeia.
    # Um build que falha nunca deixa `<cache>/<chave>` parcial.
    tmp="$WEB_BUILD_CACHE_DIR/.$key.$$.tmp"
    rm -rf "$tmp"
    if ! cp -a "$dir/build/web" "$tmp" || [[ ! -f "$tmp/index.html" ]]; then
      rm -rf "$tmp"
      echo "[web] ERRO: falha ao copiar o build para o cache ($tmp)." >&2
      exit 1
    fi
    # Sobra de execução antiga sem index.html (nunca publicada): não é um cache válido.
    if [[ -e "$cached" ]]; then
      rm -rf "$cached"
    fi
    if ! mv "$tmp" "$cached"; then
      rm -rf "$tmp"
      echo "[web] ERRO: falha ao publicar o build no cache ($cached)." >&2
      exit 1
    fi
    echo "[web] build web cacheado: $cached" >&2
    printf '%s\n' "$cached"
  ) 9>"$lock"
}

# Só imprime a chave (mesma flag do api-start.sh): testes e inspeção não rodam Flutter.
if [[ "$PRINT_CACHE_KEY" == "true" ]]; then
  if [[ -n "$GIT_REF" ]]; then
    BASE_REPO="${TARGET_DIR:-$FRONT_DIR}"
    if ! RESOLVED_REF="$(resolve_git_ref "$GIT_REF" "$BASE_REPO")"; then
      echo "[web] ERRO: ref '$GIT_REF' não existe em ${BASE_REPO:-<FRONT_DIR vazio>} (nem como origin/$GIT_REF)." >&2
      exit 2
    fi
    if ! WEB_CACHE_KEY="$(git_ref_sha "$RESOLVED_REF" "$BASE_REPO")" || [[ -z "$WEB_CACHE_KEY" ]]; then
      echo "[web] ERRO: não foi possível resolver '$GIT_REF' para um commit em $BASE_REPO." >&2
      exit 1
    fi
  else
    KEY_DIR="${TARGET_DIR:-$FRONT_DIR}"
    if ! WEB_CACHE_KEY="$(web_build_cache_key "$KEY_DIR")"; then
      echo "[web] ERRO: não foi possível calcular a chave de cache ($KEY_DIR não é um repositório git)." >&2
      exit 1
    fi
  fi
  echo "$WEB_CACHE_KEY"
  exit 0
fi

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

KEY_TO_USE=""
if [[ "$USE_DEV_KEY" == "true" ]]; then
  KEY_TO_USE="${CUSTOM_API_KEY:-${E2E_ADMIN_API_KEY:-}}"
  if [[ -z "$KEY_TO_USE" ]]; then
    echo "[web] E2E_ADMIN_API_KEY não definido em .env (use --no-dev-key ou configure .env)." >&2
    cleanup_worktree
    exit 1
  fi
fi

if [[ "$WEB_MODE" == "profile" ]]; then
  if ! WEB_BUILD_KEY="$(web_build_cache_key "$TARGET_DIR")"; then
    echo "[web] ERRO: $TARGET_DIR não é um repositório git; não há chave de cache para o build web." >&2
    cleanup_worktree
    exit 1
  fi
  if ! WEB_BUILD_DIR="$(web_ensure_build "$TARGET_DIR" "$WEB_BUILD_KEY")"; then
    cleanup_worktree
    exit 1
  fi
  # Config de runtime do app (o MESMO build serve qualquer worker): JSON 0600 em
  # $RUNS_DIR, lido pelo web-server.py do arquivo — nunca por argv (ps) nem no log.
  # Chaves vazias ficam de fora para o AppConfig cair no default do build.
  (
    umask 077
    : >"$RUNTIME_CONFIG_FILE"
  )
  E2E_WEB_CFG_BASE_URL="$BASE_URL" \
  E2E_WEB_CFG_DEV_API_KEY="$KEY_TO_USE" \
  E2E_WEB_CFG_STORAGE_NAMESPACE="$E2E_STORAGE_NAMESPACE" \
  E2E_WEB_CFG_RESET_STORAGE="$RESET_STORAGE" \
    python3 - "$RUNTIME_CONFIG_FILE" <<'PY'
import json
import os
import sys

cfg = {
    "baseUrl": os.environ["E2E_WEB_CFG_BASE_URL"],
    "storageNamespace": os.environ["E2E_WEB_CFG_STORAGE_NAMESPACE"],
    "resetStorageOnBoot": os.environ["E2E_WEB_CFG_RESET_STORAGE"] == "true",
    "enableWebSemantics": True,
}
# `--no-dev-key`: a chave simplesmente não entra no objeto injetado.
dev_key = os.environ.get("E2E_WEB_CFG_DEV_API_KEY", "")
if dev_key:
    cfg["devApiKey"] = dev_key
with open(sys.argv[1], "w", encoding="utf-8") as fh:
    json.dump(cfg, fh)
    fh.write("\n")
PY

  echo "[web] iniciando o bundle '$WEB_BUILD_KEY' em http://$WEB_HOSTNAME:$E2E_WEB_PORT (proxy $BASE_URL, devKey=$USE_DEV_KEY)..."
  : > "$LOG_FILE"
  (
    E2E_WEB_RUNTIME_CONFIG_FILE="$RUNTIME_CONFIG_FILE" \
      exec setsid python3 "$WEB_SERVER" \
        --dir "$WEB_BUILD_DIR" \
        --host "$WEB_HOSTNAME" \
        --port "$E2E_WEB_PORT"
  ) >>"$LOG_FILE" 2>&1 &
else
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
fi

WEB_PID=$!
echo "$WEB_PID" > "$PID_FILE"

# Pronto quando o processo está de pé E a porta entrega o app: no modo dev o
# `flutter run` anuncia "is being served at" no log; no profile o web-server.py loga
# a linha de escuta antes de aceitar conexões.
web_ready() {
  if [[ "$WEB_MODE" == dev ]]; then
    grep -q "is being served at" "$LOG_FILE" 2>/dev/null || return 1
  else
    grep -q "\[web-server\] ouvindo" "$LOG_FILE" 2>/dev/null || return 1
  fi
  curl -fsS "http://$WEB_HOSTNAME:$E2E_WEB_PORT" >/dev/null 2>&1
}

# Poll curto no profile (o servidor sobe em ~100 ms; cache hit precisa ficar < 3 s) e o
# de sempre no dev, onde cada iteração baixa o bundle de um dev server ainda frio.
POLL_MS=1000
[[ "$WEB_MODE" == profile ]] && POLL_MS=200
POLL_SLEEP="$(awk -v ms="$POLL_MS" 'BEGIN { printf "%.3f", ms / 1000 }')"
STEPS=$(( TIMEOUT_SEC * 1000 / POLL_MS ))
WEB_START_MS="$(date +%s%3N)"

for _ in $(seq 1 "$STEPS"); do
  if ! kill -0 "$WEB_PID" 2>/dev/null; then
    echo "[web] processo encerrou prematuramente. Últimas linhas do log:" >&2
    tail -n 60 "$LOG_FILE" >&2
    rm -f "$PID_FILE"
    cleanup_worktree
    exit 1
  fi
  if web_ready; then
    # Rota da sessão: https://w<k>-web.<sessão>.localhost -> bundle/estático deste worker.
    # Host é reescrito para 127.0.0.1:<porta> (o que o servidor escuta).
    e2e_route_register "$E2E_WORKER" web "$E2E_WEB_PORT" \
      --upstream "http://127.0.0.1:$E2E_WEB_PORT" || true
    if [[ "$E2E_PORTLESS" == 1 ]] && ! curl -fsS --max-time 10 "$WEB_URL" >/dev/null 2>&1; then
      echo "[web] AVISO: a rota $WEB_URL não respondeu; confira 'portless doctor' (CA confiável?) e 'portless list'." >&2
    fi
    ELAPSED_MS=$(( $(date +%s%3N) - WEB_START_MS ))
    ELAPSED_S="$(awk -v ms="$ELAPSED_MS" 'BEGIN { printf "%.1f", ms / 1000 }')"
    if [[ "$WEB_MODE" == profile ]]; then
      echo "[web] pronto em http://$WEB_HOSTNAME:$E2E_WEB_PORT (${ELAPSED_S}s, pid=$WEB_PID, modo=profile, build=${WEB_BUILD_KEY:0:12})."
    else
      echo "[web] pronto em http://$WEB_HOSTNAME:$E2E_WEB_PORT (${ELAPSED_S}s, pid=$WEB_PID, modo=dev)."
    fi
    echo "[web] URL do Maestro: $WEB_URL (BASE_URL=$BASE_URL)"
    exit 0
  fi
  sleep "$POLL_SLEEP"
done

echo "[web] timeout após ${TIMEOUT_SEC}s aguardando servidor Flutter Web. Encerrando processo e exibindo log:" >&2
stop_process_group "$PID_FILE" "web" >&2
cleanup_worktree
tail -n 60 "$LOG_FILE" >&2
exit 1
