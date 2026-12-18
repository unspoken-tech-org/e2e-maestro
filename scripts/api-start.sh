#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

TARGET_DIR=""
GIT_REF=""
TIMEOUT_SEC="${E2E_API_TIMEOUT_SEC:-120}"
PRINT_CACHE_KEY=false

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

PID_FILE="$RUNS_DIR/api.pid"
WORKTREE_FILE="$RUNS_DIR/api.worktree"
LOG_FILE="$RUNS_DIR/api.log"

if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
  echo "[api] já está rodando (pid=$(cat "$PID_FILE")). Rode api-stop.sh primeiro." >&2
  exit 1
fi

# Modo portless: a porta efêmera desta stack pode ter sido tomada por outra sessão
# enquanto ela estava parada — e2e_port_reserve realoca e regrava ports.env (a rota
# é re-registrada no fim). Porta pinada/modo legado: erro, como sempre.
if ! e2e_port_reserve E2E_API_PORT api; then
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

# --- bootJar cacheado por SHA --------------------------------------------------
# Modo default: `java -jar` com um bootJar já construído e cacheado por SHA do
# diretório, em vez de `./gradlew bootRun` (que configura o Gradle e sobe a JVM a
# cada worker). `E2E_API_MODE=bootrun` mantém o caminho antigo, sem cache.
API_MODE="${E2E_API_MODE:-jar}"
API_JAR_CACHE_DIR="${E2E_API_JAR_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/workshop-e2e-stack/api-jars}"
BUILD_LOG="$RUNS_DIR/api-build.log"
case "$API_MODE" in
  jar|bootrun) ;;
  *)
    echo "[api] ERRO: E2E_API_MODE inválido ('$API_MODE'); use jar (default) ou bootrun." >&2
    cleanup_worktree
    exit 2
    ;;
esac

# Chave de cache do jar: SHA do checkout/worktree; com alterações locais, também o
# hash de `git status --porcelain` + `git diff` + `git diff --cached` (senão um
# arquivo editado sem commit reusaria o jar de antes). Sem git, não há chave.
api_jar_cache_key() {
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

# Imprime o caminho do jar em cache, construindo-o em cache miss. O build roda sob
# `flock` (chave) e o jar só aparece no cache por `mv` atômico: vários workers
# paralelos no mesmo SHA nunca constroem duas vezes nem leem um jar incompleto.
api_ensure_jar() {
  local dir="$1" key="$2" cached lock jar tmp
  cached="$API_JAR_CACHE_DIR/$key.jar"
  if [[ -s "$cached" ]]; then
    echo "[api] jar em cache: $cached" >&2
    printf '%s\n' "$cached"
    return 0
  fi
  mkdir -p "$API_JAR_CACHE_DIR"
  lock="$API_JAR_CACHE_DIR/$key.lock"
  (
    flock -x 9 || { echo "[api] ERRO: falha ao obter lock ($lock)." >&2; exit 1; }
    if [[ -s "$cached" ]]; then
      echo "[api] jar em cache (outro worker construiu): $cached" >&2
      printf '%s\n' "$cached"
      exit 0
    fi
    echo "[api] cache miss ($key): gerando :apps:api:bootJar em $dir (log: $BUILD_LOG)..." >&2
    if ! ( cd "$dir" && ./gradlew :apps:api:bootJar --no-daemon --console=plain ) >"$BUILD_LOG" 2>&1; then
      echo "[api] ERRO: :apps:api:bootJar falhou. Últimas linhas de $BUILD_LOG:" >&2
      tail -n 40 "$BUILD_LOG" >&2
      exit 1
    fi
    # archivesName=workshop (apps/api/build.gradle): o executável é o .jar sem `-plain`.
    jar="$(ls -1t "$dir"/apps/api/build/libs/*.jar 2>/dev/null | grep -v -- '-plain\.jar$' | head -1 || true)"
    if [[ -z "$jar" || ! -s "$jar" ]]; then
      echo "[api] ERRO: bootJar não gerou jar em $dir/apps/api/build/libs/." >&2
      exit 1
    fi
    tmp="$API_JAR_CACHE_DIR/.$key.$$.jar"
    if ! cp -f "$jar" "$tmp" || ! mv -f "$tmp" "$cached"; then
      rm -f "$tmp"
      echo "[api] ERRO: falha ao gravar o jar no cache ($cached)." >&2
      exit 1
    fi
    echo "[api] bootJar cacheado: $cached ($(basename "$jar"))" >&2
    printf '%s\n' "$cached"
  ) 9>"$lock"
}

if [[ "$PRINT_CACHE_KEY" == "true" ]]; then
  if ! API_CACHE_KEY="$(api_jar_cache_key "$TARGET_DIR")"; then
    echo "[api] ERRO: não foi possível calcular a chave de cache ($TARGET_DIR não é um repositório git)." >&2
    cleanup_worktree
    exit 1
  fi
  echo "$API_CACHE_KEY"
  cleanup_worktree
  exit 0
fi

API_RUN_CMD=()
# Modo efetivo: um diretório sem git (ex.: `$TMP/api` dos testes de `scripts/tests/`)
# não tem SHA para chave de cache; cai para bootRun em vez de falhar.
API_EFFECTIVE_MODE="$API_MODE"
if [[ "$API_MODE" == "bootrun" ]]; then
  echo "[api] modo bootRun (E2E_API_MODE=bootrun): sem cache de bootJar." >&2
  API_RUN_CMD=(./gradlew :apps:api:bootRun --no-daemon --console=plain)
elif [[ "$API_MODE" == "jar" ]]; then
  if ! API_CACHE_KEY="$(api_jar_cache_key "$TARGET_DIR")"; then
    echo "[api] AVISO: $TARGET_DIR não é um repositório git; usando bootRun sem cache." >&2
    API_EFFECTIVE_MODE=bootrun
    API_RUN_CMD=(./gradlew :apps:api:bootRun --no-daemon --console=plain)
  else
    if ! JAR_PATH="$(api_ensure_jar "$TARGET_DIR" "$API_CACHE_KEY")"; then
      cleanup_worktree
      exit 1
    fi
    # O bootJar exclui keys/** (apps/api/build.gradle): aponta as chaves de dev do
    # profile local para os arquivos do checkout (o que o bootRun lia do classpath).
    # Normaliza para caminho absoluto pois o java roda após cd "$TARGET_DIR".
    ABS_TARGET_DIR="$(cd "$TARGET_DIR" && pwd -P)"
    KEYS_DIR="$ABS_TARGET_DIR/apps/api/src/main/resources/keys"
    JWT_ARGS=()
    if [[ -f "$KEYS_DIR/public.pem" && -f "$KEYS_DIR/private-pkcs8.pem" ]]; then
      JWT_ARGS=(
        --jwt.rsa.public-key="file:$KEYS_DIR/public.pem"
        --jwt.rsa.private-key="file:$KEYS_DIR/private-pkcs8.pem"
      )
    else
      echo "[api] AVISO: chaves JWT locais ausentes em $KEYS_DIR; a API pode não assinar tokens." >&2
    fi
    API_RUN_CMD=(java -XX:TieredStopAtLevel=1 -jar "$JAR_PATH" "${JWT_ARGS[@]}")
  fi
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

# Fotos da OS (F2/WORKS-118): a API assina URLs do bucket S3-compatível deste worker.
# `enabled=false` mantém o comportamento antigo (operações de foto -> 502
# photo-storage.unavailable) e dispensa o gateway.
PHOTOS_ENV=()
if [[ "$E2E_PHOTOS_STORAGE" == "1" ]]; then
  # Bucket do worker: o gateway é um só para todos, o isolamento é por bucket (como o
  # banco é por database). Idempotente: cria se faltar, nada faz se já existe.
  if ! bash "$E2E_ROOT/scripts/s3-bucket.sh" "$E2E_S3_BUCKET" >/dev/null; then
    echo "[api] ERRO: gateway S3 das fotos inacessível em $(e2e_s3_endpoint) (bucket $E2E_S3_BUCKET)." >&2
    echo "[api]       Suba/repare o harness com: bash workshop-e2e-stack/scripts/db-up.sh" >&2
    echo "[api]       Ou suba a API sem fotos: E2E_PHOTOS_STORAGE=0 bash workshop-e2e-stack/scripts/api-start.sh" >&2
    cleanup_worktree
    exit 1
  fi
  PHOTOS_ENV=(
    APP_PHOTOS_STORAGE_ENABLED=true
    APP_PHOTOS_STORAGE_ENDPOINT="$(e2e_s3_endpoint)"
    APP_PHOTOS_STORAGE_BUCKET="$E2E_S3_BUCKET"
    APP_PHOTOS_STORAGE_REGION="$E2E_S3_REGION"
    APP_PHOTOS_STORAGE_PATH_STYLE=true
    APP_PHOTOS_STORAGE_CHUNKED_ENCODING=false
    APP_PHOTOS_STORAGE_CHECKSUM_VALIDATION=when-required
    APP_PHOTOS_STORAGE_ACCESS_KEY="$E2E_S3_ACCESS_KEY"
    APP_PHOTOS_STORAGE_SECRET_KEY="$E2E_S3_SECRET_KEY"
    # Leitura de etiqueta (A1/WORKS-167): coleta opt-in de amostras usa o mesmo
    # bucket (`label-scan-samples/{scanId}`); `E2E_LABEL_SCAN_SAMPLES=0` desliga.
    APP_LABEL_SCAN_SAMPLE_COLLECTION_ENABLED="$([[ "${E2E_LABEL_SCAN_SAMPLES:-1}" == 0 ]] && echo false || echo true)"
  )
  echo "[api] fotos: storage habilitado em $(e2e_s3_endpoint) (bucket $E2E_S3_BUCKET)."
else
  echo "[api] fotos: E2E_PHOTOS_STORAGE=0 (app.photos.storage.enabled=false; operações de foto respondem 502)."
fi

# Fixture sintética da leitura de etiqueta (WORKS-169): repassada para a API Spring
# como APP_LABEL_SCAN_FAKE_FIXTURE somente quando definida e não vazia.
LABEL_FIXTURE_ENV=()
if [[ -n "${E2E_LABEL_SCAN_FIXTURE:-}" ]]; then
  LABEL_FIXTURE_ENV=(APP_LABEL_SCAN_FAKE_FIXTURE="$E2E_LABEL_SCAN_FIXTURE")
  echo "[api] label scan: fixture sintética ativa (E2E_LABEL_SCAN_FIXTURE -> APP_LABEL_SCAN_FAKE_FIXTURE)."
fi

# Modo portless: garante o daemon do proxy de pé ANTES de resolver URLs/CORS
# (com o proxy parado, `portless get` devolve fallback http://...:1355 em vez de https://).
if [[ "$E2E_PORTLESS" == 1 ]]; then
  e2e_portless_ensure_proxy || { cleanup_worktree; exit 1; }
fi

# Origens aceitas pela API: loopback do worker + URL pública do Flutter Web desta
# sessão (HTTPS do portless) + `stack-up.sh --extra-origin`. Sem duplicatas.
CORS_ORIGINS="$(e2e_cors_origins)"
if [[ -n "${E2E_CORS_EXTRA_ORIGINS:-}" ]]; then
  echo "[api] CORS extra: $E2E_CORS_EXTRA_ORIGINS"
fi

echo "[api] iniciando $API_EFFECTIVE_MODE em $TARGET_DIR (porta $E2E_API_PORT, DB $E2E_DB_HOST:$E2E_DB_PORT)..."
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
    ${PHOTOS_ENV[@]+"${PHOTOS_ENV[@]}"} \
    ${LABEL_FIXTURE_ENV[@]+"${LABEL_FIXTURE_ENV[@]}"} \
    "${API_RUN_CMD[@]}"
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
    # Rota da sessão (portless): https://w<k>-api.<sessão>.localhost -> esta API.
    # Sem ela o navegador/cenários não enxergam a API desta stack.
    e2e_route_register "$E2E_WORKER" api "$E2E_API_PORT" || true
    echo "[api] pronta em $HEALTH_URL (${i}s, pid=$API_PID)."
    echo "[api] origem CORS do web: $(e2e_web_url)"
    exit 0
  fi
  sleep 1
done

echo "[api] timeout após ${TIMEOUT_SEC}s aguardando $HEALTH_URL. Encerrando processo e exibindo log:" >&2
stop_process_group "$PID_FILE" "api" >&2
cleanup_worktree
tail -n 60 "$LOG_FILE" >&2
exit 1
