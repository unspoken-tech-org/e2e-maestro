#!/usr/bin/env bash
# Testa o modo `profile` do Flutter Web (WORKS-68) SEM Flutter, SEM banco e SEM stack:
#   1. chave de cache do build (`web-start.sh --print-cache-key`): SHA limpo, `-dirty`
#      com edição/untracked, imune a arquivo ignorado (`build/`), estável e igual ao SHA
#      resolvido por `--ref`;
#   2. `web-server.py`: serving estático, `window.__E2E_CONFIG__` injetado em memória
#      (com e sem `devApiKey`, `resetStorageOnBoot` f/false), `Cache-Control: no-store`
#      no index.html, MIME de .js/.wasm/.css/.ttf, `index.html` do cache intacto no disco,
#      log sem a devApiKey, 404 de asset e fallback de rota de SPA;
#   3. `web-start.sh` + `web-stop.sh` de ponta a ponta com um cache pré-populado
#      (`E2E_WEB_CACHE_DIR`): cache hit < 3 s, config do worker injetado, chave fora de
#      `ps`/`web.log`, `--no-dev-key --keep-storage`, stop limpo;
#   4. concorrência: dois workers no MESMO SHA constroem UMA vez (flock) e nenhum
#      diretório parcial (.tmp) sobra no cache;
#   5. `E2E_WEB_MODE=dev` mantém o caminho legado (`flutter run -d web-server` com os
#      --dart-define de sempre) e `E2E_WEB_MODE` inválido sai com 2.
#
# Uso: bash e2e-maestro/scripts/test-web-profile.sh
#
# Hermético: cada caso roda em `env -i` com E2E_RUNS_DIR/E2E_WEB_PORT/E2E_WEB_CACHE_DIR
# temporários, E2E_USE_PORTLESS=0 e um `flutter` stub no PATH. Nada toca a stack do
# desenvolvedor (nem portas fixas, nem o cache real de builds).
set -uo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$E2E_ROOT/scripts"
REAL_PATH="$PATH"
ADMIN_KEY="e2e-maestro-admin-key-synthetic-0001"

fails=0
check() { # <descrição> <esperado> <obtido>
  if [[ "$2" == "$3" ]]; then
    echo "ok   $1 ($3)"
  else
    echo "FAIL $1: esperado '$2', obtido '$3'"
    fails=$((fails + 1))
  fi
}
check_true() { # <descrição> <comando...>
  local desc="$1"; shift
  if "$@"; then
    echo "ok   $desc"
  else
    echo "FAIL $desc"
    fails=$((fails + 1))
  fi
}
check_absent_text() { # <descrição> <padrão> <texto>
  if [[ "$3" == *"$2"* ]]; then
    echo "FAIL $1: '$2' vazou"
    fails=$((fails + 1))
  else
    echo "ok   $1"
  fi
}
check_absent_file() { # <descrição> <padrão> <arquivo>
  if [[ -f "$3" ]] && grep -qF -- "$2" "$3" 2>/dev/null; then
    echo "FAIL $1: '$2' apareceu em $3"
    fails=$((fails + 1))
  else
    echo "ok   $1"
  fi
}
check_port_free() { # <descrição> <porta>
  if port_open "$2"; then
    echo "FAIL $1: porta $2 continua aberta"
    fails=$((fails + 1))
  else
    echo "ok   $1"
  fi
}

TMP="$(mktemp -d "${TMPDIR:-/tmp}/web-profile-test.XXXXXX")"
[[ "$TMP" == *" "* ]] && { echo "FAIL: diretório temporário com espaço ($TMP)."; exit 1; }
CACHE_DIR="$TMP/cache"
PATH_PREFIX=""
SERVER_PIDS=()

cleanup() {
  local f pid
  for f in "$TMP"/runs*/web.pid; do
    [[ -f "$f" ]] || continue
    pid="$(cat "$f" 2>/dev/null || true)"
    [[ -n "$pid" ]] || continue
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in ${SERVER_PIDS[@]+"${SERVER_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

free_port_avoid() { # [porta já usada...] -> porta livre (0 no bind) fora das usadas
  python3 - "$@" <<'PY'
import socket
import sys

used = {int(a) for a in sys.argv[1:] if a.isdigit()}
for _ in range(50):
    sock = socket.socket()
    try:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    finally:
        sock.close()
    if port not in used:
        print(port)
        sys.exit(0)
sys.exit(1)
PY
}

port_open() { # <porta>
  python3 -c "import socket,sys;s=socket.socket();s.settimeout(0.5);sys.exit(0 if s.connect_ex(('127.0.0.1',int(sys.argv[1])))==0 else 1)" "$1"
}

wait_http() { # <url>
  local url="$1"
  for _ in $(seq 1 100); do
    curl -fsS --max-time 2 "$url" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}

# Ambiente hermético de um caso: `env -i` para nenhuma E2E_* do chamador vazar. O
# `.env`/`.env.example` do repo é lido pelo lib.sh, mas o que este teste decide vem daqui.
CASE_ENV=()
CASE_EXTRA=()
case_env() { # <runs_dir> <web_port> [VAR=valor ...]
  local runs="$1" port="$2"; shift 2
  CASE_ENV=(
    "HOME=$HOME"
    "PATH=${PATH_PREFIX:+$PATH_PREFIX:}$REAL_PATH"
    "E2E_RUNS_DIR=$runs"
    "E2E_WEB_PORT=$port"
    "E2E_USE_PORTLESS=0"
    "E2E_SESSION_ID=web-profile-test"
    "E2E_STORAGE_NAMESPACE=e2e_web_profile_ns"
    "E2E_ADMIN_API_KEY=$ADMIN_KEY"
    "E2E_WEB_CACHE_DIR=$CACHE_DIR"
    "$@"
    ${CASE_EXTRA[@]+"${CASE_EXTRA[@]}"}
  )
}
run_web_start() { # <runs_dir> <porta> [args do web-start.sh...]
  local runs="$1" port="$2"; shift 2
  case_env "$runs" "$port"
  env -i "${CASE_ENV[@]}" bash "$SCRIPTS/web-start.sh" "$@"
}
run_web_stop() { # <runs_dir> <porta>
  case_env "$1" "$2"
  env -i "${CASE_ENV[@]}" bash "$SCRIPTS/web-stop.sh"
}
run_web_key() { # <runs_dir> <porta> [args...] -> imprime a chave de cache
  local runs="$1" port="$2"; shift 2
  case_env "$runs" "$port"
  env -i "${CASE_ENV[@]}" bash "$SCRIPTS/web-start.sh" --print-cache-key "$@"
}

# Extrai um campo do `window.__E2E_CONFIG__` injetado no HTML (ou <sem-config>/<ausente>).
page_field() { # <html> <chave>
  python3 - "$1" "$2" <<'PY'
import json
import re
import sys

html, key = sys.argv[1], sys.argv[2]
match = re.search(r"window\.__E2E_CONFIG__\s*=\s*(\{.*?\});", html, re.S)
if not match:
    print("<sem-config>")
    raise SystemExit(0)
value = json.loads(match.group(1)).get(key, "<ausente>")
print(str(value).lower() if isinstance(value, bool) else value)
PY
}

server_start() { # <porta> <dir> <config_json> <log>
  E2E_WEB_RUNTIME_CONFIG_JSON="$3" \
    python3 "$SCRIPTS/web-server.py" --dir "$2" --host 127.0.0.1 --port "$1" \
    >"$4" 2>&1 &
  SERVER_PID=$!
  SERVER_PIDS+=("$SERVER_PID")
}
server_stop() {
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

# --- fixture: checkout do front (git) + build web mínimo ---------------------------
FRONT="$TMP/front"
mkdir -p "$FRONT/web"
git -C "$TMP" init -q front
printf 'name: e2e_web_profile\n' >"$FRONT/pubspec.yaml"
printf '<!DOCTYPE html>\n<html>\n<head>\n<meta charset="UTF-8">\n<title>e2e</title>\n</head>\n<body>ok</body>\n</html>\n' \
  >"$FRONT/web/index.html"
printf 'build/\n' >"$FRONT/.gitignore"
git -C "$FRONT" add -A
git -C "$FRONT" -c user.email=e2e@test -c user.name=e2e commit -q -m "front"
HEAD_SHA="$(git -C "$FRONT" rev-parse HEAD)"

BUILD="$TMP/build"
mkdir -p "$BUILD/assets"
printf '<!DOCTYPE html>\n<html>\n<head>\n<meta charset="UTF-8">\n<title>e2e</title>\n</head>\n<body><script src="flutter_bootstrap.js" async></script></body>\n</html>\n' \
  >"$BUILD/index.html"
printf 'console.log("main");\n' >"$BUILD/main.dart.js"
printf '\0asm\1\0\0\0' >"$BUILD/main.dart.wasm"
printf '{"manifest":true}\n' >"$BUILD/manifest.json"
printf 'body{}\n' >"$BUILD/assets/style.css"
printf 'font' >"$BUILD/assets/font.ttf"
INDEX_SHA_BEFORE="$(sha256sum "$BUILD/index.html" | cut -d' ' -f1)"

# --- 1) chave de cache do build ---------------------------------------------------
echo "1) web-start.sh --print-cache-key: SHA limpo, dirty, ignorado e --ref"
key_clean="$(run_web_key "$TMP/runs-key" 1 "$FRONT")"
key_clean2="$(run_web_key "$TMP/runs-key" 1 "$FRONT")"
check "checkout limpo usa o SHA do HEAD" "$HEAD_SHA" "$key_clean"
check "chave determinística entre execuções" "$key_clean" "$key_clean2"

mkdir -p "$FRONT/build/web"
printf 'gerado\n' >"$FRONT/build/web/index.html"
check "arquivo ignorado (build/) não invalida o cache" "$key_clean" \
  "$(run_web_key "$TMP/runs-key" 1 "$FRONT")"
rm -rf "$FRONT/build"

printf '// editado\n' >>"$FRONT/web/index.html"
key_dirty="$(run_web_key "$TMP/runs-key" 1 "$FRONT")"
check_true "edição tracked muda a chave ($key_dirty)" test "$key_dirty" != "$key_clean"
check_true "chave suja carrega -dirty (mesmo formato do bootJar)" \
  bash -c "[[ '$key_dirty' == '$HEAD_SHA'-dirty* ]]"
git -C "$FRONT" checkout -q -- web/index.html
check "chave volta ao SHA depois de restaurar" "$key_clean" \
  "$(run_web_key "$TMP/runs-key" 1 "$FRONT")"

printf 'novo\n' >"$FRONT/novo_arquivo.txt"
key_untracked="$(run_web_key "$TMP/runs-key" 1 "$FRONT")"
check_true "arquivo untracked não ignorado invalida o cache ($key_untracked)" \
  test "$key_untracked" != "$key_clean"
rm -f "$FRONT/novo_arquivo.txt"

git -C "$FRONT" tag v-e2e
check "--ref <tag> usa o SHA resolvido" "$HEAD_SHA" \
  "$(run_web_key "$TMP/runs-key" 1 --ref v-e2e "$FRONT")"
REF_ERR="$(run_web_key "$TMP/runs-key" 1 --ref ref-inexistente "$FRONT" 2>&1)"
REF_RC=$?
check "ref inexistente sai com 2" "2" "$REF_RC"
check_true "ref inexistente explica o erro" grep -q "ref-inexistente" <<<"$REF_ERR"

# --- 2) web-server.py: serving estático + injeção do config ------------------------
echo "2) web-server.py: config injetado em memória, no-store, MIME e cache intacto"
SERVER_PORT="$(free_port_avoid)"
SERVER_LOG="$TMP/server.log"
server_start "$SERVER_PORT" "$BUILD" \
  "{\"baseUrl\":\"http://127.0.0.1:8086\",\"devApiKey\":\"$ADMIN_KEY\",\"storageNamespace\":\"e2e_web_profile_ns\",\"resetStorageOnBoot\":true,\"enableWebSemantics\":true}" \
  "$SERVER_LOG"
check_true "web-server.py sobe na porta do worker" wait_http "http://127.0.0.1:$SERVER_PORT/"
PAGE="$(curl -fsS "http://127.0.0.1:$SERVER_PORT/")"
check_true "index.html injeta window.__E2E_CONFIG__" grep -q "window.__E2E_CONFIG__" <<<"$PAGE"
check "devApiKey injetada" "$ADMIN_KEY" "$(page_field "$PAGE" devApiKey)"
check "baseUrl injetada" "http://127.0.0.1:8086" "$(page_field "$PAGE" baseUrl)"
check "storageNamespace injetado" "e2e_web_profile_ns" "$(page_field "$PAGE" storageNamespace)"
check "resetStorageOnBoot true" "true" "$(page_field "$PAGE" resetStorageOnBoot)"
check "enableWebSemantics true" "true" "$(page_field "$PAGE" enableWebSemantics)"
check_true "config injetado antes do <script> do app" \
  bash -c "[[ '${PAGE}' == *'window.__E2E_CONFIG__'*'flutter_bootstrap.js'* ]]"

INDEX_HEADERS="$(curl -fsS -D - -o /dev/null "http://127.0.0.1:$SERVER_PORT/")"
check_true "index.html com Cache-Control: no-store" \
  grep -qi "^cache-control: no-store" <<<"$INDEX_HEADERS"
JS_HEADERS="$(curl -fsS -D - -o /dev/null "http://127.0.0.1:$SERVER_PORT/main.dart.js")"
check_true ".js servido como text/javascript" \
  grep -qi "^content-type: text/javascript" <<<"$JS_HEADERS"
WASM_HEADERS="$(curl -fsS -D - -o /dev/null "http://127.0.0.1:$SERVER_PORT/main.dart.wasm")"
check_true ".wasm servido como application/wasm" \
  grep -qi "^content-type: application/wasm" <<<"$WASM_HEADERS"
TTF_HEADERS="$(curl -fsS -D - -o /dev/null "http://127.0.0.1:$SERVER_PORT/assets/font.ttf")"
check_true ".ttf servido como font/ttf" grep -qi "^content-type: font/ttf" <<<"$TTF_HEADERS"
CSS_HEADERS="$(curl -fsS -D - -o /dev/null "http://127.0.0.1:$SERVER_PORT/assets/style.css")"
check_true ".css servido como text/css" grep -qi "^content-type: text/css" <<<"$CSS_HEADERS"
check "404 para asset inexistente com extensão" "404" \
  "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$SERVER_PORT/nao-existe.png")"
check "rota de SPA (sem extensão) cai no index.html" "200" \
  "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$SERVER_PORT/home")"
check "index.html do cache intacto no disco" "$INDEX_SHA_BEFORE" \
  "$(sha256sum "$BUILD/index.html" | cut -d' ' -f1)"
check_absent_file "log do servidor não vaza a devApiKey" "$ADMIN_KEY" "$SERVER_LOG"
check_absent_text "devApiKey fora do argv do servidor (ps)" "$ADMIN_KEY" \
  "$(ps -o args= -p "$SERVER_PID" 2>/dev/null || true)"
server_stop "$SERVER_PID"

# `--no-dev-key`: a chave não entra no objeto injetado (não cai no --dart-define).
SERVER_LOG="$TMP/server-nokey.log"
SERVER_PORT="$(free_port_avoid "$SERVER_PORT")"
server_start "$SERVER_PORT" "$BUILD" \
  "{\"baseUrl\":\"http://127.0.0.1:8086\",\"storageNamespace\":\"e2e_web_profile_ns\",\"resetStorageOnBoot\":false,\"enableWebSemantics\":true}" \
  "$SERVER_LOG"
check_true "web-server.py sobe sem devApiKey" wait_http "http://127.0.0.1:$SERVER_PORT/"
PAGE="$(curl -fsS "http://127.0.0.1:$SERVER_PORT/")"
check "sem devApiKey no config injetado" "<ausente>" "$(page_field "$PAGE" devApiKey)"
check "resetStorageOnBoot false" "false" "$(page_field "$PAGE" resetStorageOnBoot)"
check_true "log lista só as chaves do config" grep -q \
  "config: baseUrl,enableWebSemantics,resetStorageOnBoot,storageNamespace" "$SERVER_LOG"
server_stop "$SERVER_PID"

# --- 3) web-start.sh + web-stop.sh de ponta a ponta, cache hit ---------------------
echo "3) web-start.sh + web-stop.sh (profile): cache hit < 3 s, config do worker, stop limpo"
mkdir -p "$CACHE_DIR/$key_clean"
cp "$BUILD/index.html" "$CACHE_DIR/$key_clean/index.html"
printf 'console.log("dummy");\n' >"$CACHE_DIR/$key_clean/main.dart.js"
printf '\0asm\1\0\0\0' >"$CACHE_DIR/$key_clean/main.dart.wasm"

RUNS_A="$TMP/runs-a"
PORT_A="$(free_port_avoid "$SERVER_PORT")"
START_MS="$(date +%s%3N)"
OUT_A="$(run_web_start "$RUNS_A" "$PORT_A" "$FRONT" 2>&1)"
RC_A=$?
ELAPSED_MS_A=$(( $(date +%s%3N) - START_MS ))
[[ "$RC_A" == 0 ]] || echo "$OUT_A"
check "web-start.sh (profile, cache hit) sai com 0" "0" "$RC_A"
check_true "cache hit sobe em < 3 s (${ELAPSED_MS_A}ms)" test "$ELAPSED_MS_A" -lt 3000
check_true "web.log registra a escuta do servidor estático" \
  grep -q "\[web-server\] ouvindo" "$RUNS_A/web.log"

PAGE="$(curl -fsS "http://localhost:$PORT_A/")"
check "baseUrl do worker injetada" "http://127.0.0.1:8086" "$(page_field "$PAGE" baseUrl)"
check "storageNamespace do worker injetado" "e2e_web_profile_ns" "$(page_field "$PAGE" storageNamespace)"
check "devApiKey do worker injetada" "$ADMIN_KEY" "$(page_field "$PAGE" devApiKey)"
check "resetStorageOnBoot true (boot padrão)" "true" "$(page_field "$PAGE" resetStorageOnBoot)"
check "config de runtime gravado com 0600" "600" \
  "$(stat -c '%a' "$RUNS_A/web.runtime-config.json" 2>/dev/null || echo '<ausente>')"
check_absent_text "devApiKey fora do argv do servidor (ps)" "$ADMIN_KEY" \
  "$(ps -o args= -p "$(cat "$RUNS_A/web.pid")" 2>/dev/null || true)"
check_absent_file "devApiKey fora do web.log" "$ADMIN_KEY" "$RUNS_A/web.log"

run_web_stop "$RUNS_A" "$PORT_A" >/dev/null 2>&1
check "web-stop.sh sai com 0" "0" "$?"
check_port_free "web-stop.sh libera a porta" "$PORT_A"
check_true "web-stop.sh remove o PID file" test ! -f "$RUNS_A/web.pid"
check_true "web-stop.sh remove o config de runtime" test ! -f "$RUNS_A/web.runtime-config.json"

# `--no-dev-key --keep-storage`: o MESMO build, sem chave e sem reset de storage.
RUNS_B="$TMP/runs-b"
PORT_B="$(free_port_avoid "$PORT_A")"
OUT_B="$(run_web_start "$RUNS_B" "$PORT_B" "$FRONT" --no-dev-key --keep-storage 2>&1)"
RC_B=$?
[[ "$RC_B" == 0 ]] || echo "$OUT_B"
check "web-start.sh --no-dev-key --keep-storage sai com 0" "0" "$RC_B"
PAGE="$(curl -fsS "http://localhost:$PORT_B/")"
check "--no-dev-key: sem devApiKey no config injetado" "<ausente>" "$(page_field "$PAGE" devApiKey)"
check "--keep-storage: resetStorageOnBoot false" "false" "$(page_field "$PAGE" resetStorageOnBoot)"
check "mesmo build: baseUrl continua injetada" "http://127.0.0.1:8086" \
  "$(page_field "$PAGE" baseUrl)"
run_web_stop "$RUNS_B" "$PORT_B" >/dev/null 2>&1
check_port_free "web-stop.sh do caso --no-dev-key libera a porta" "$PORT_B"

# --- 4) dois workers no mesmo SHA: um único build (flock) --------------------------
echo "4) concorrência: dois workers no mesmo SHA constroem UMA vez e nada parcial sobra"
mkdir -p "$TMP/bin"
cat >"$TMP/bin/flutter" <<'SH'
#!/usr/bin/env bash
# Stub: registra a chamada e publica um build/web mínimo (o teste não compila Dart).
printf '%s\n' "$*" >>"$FAKE_FLUTTER_CALLS"
sleep 1
mkdir -p build/web
printf '<!DOCTYPE html>\n<html>\n<head></head>\n<body>build</body>\n</html>\n' >build/web/index.html
printf 'console.log("stub");\n' >build/web/main.dart.js
printf '\0asm\1\0\0\0' >build/web/main.dart.wasm
SH
chmod +x "$TMP/bin/flutter"
PATH_PREFIX="$TMP/bin"
BUILD_CACHE="$TMP/cache-build"
BUILD_CALLS="$TMP/flutter-calls.txt"
RUNS_C1="$TMP/runs-c1"
RUNS_C2="$TMP/runs-c2"
PORT_C1="$(free_port_avoid "$PORT_B")"
PORT_C2="$(free_port_avoid "$PORT_B" "$PORT_C1")"
case_env "$RUNS_C1" "$PORT_C1" "E2E_WEB_CACHE_DIR=$BUILD_CACHE" "FAKE_FLUTTER_CALLS=$BUILD_CALLS"
(
  env -i "${CASE_ENV[@]}" bash "$SCRIPTS/web-start.sh" "$FRONT"
) >"$TMP/c1.log" 2>&1 &
C1_PID=$!
case_env "$RUNS_C2" "$PORT_C2" "E2E_WEB_CACHE_DIR=$BUILD_CACHE" "FAKE_FLUTTER_CALLS=$BUILD_CALLS"
(
  env -i "${CASE_ENV[@]}" bash "$SCRIPTS/web-start.sh" "$FRONT"
) >"$TMP/c2.log" 2>&1 &
C2_PID=$!
wait "$C1_PID"; RC_C1=$?
wait "$C2_PID"; RC_C2=$?
[[ "$RC_C1" == 0 ]] || cat "$TMP/c1.log"
[[ "$RC_C2" == 0 ]] || cat "$TMP/c2.log"
check "worker concorrente 1 sobe com 0" "0" "$RC_C1"
check "worker concorrente 2 sobe com 0" "0" "$RC_C2"
BUILD_COUNT=0
[[ -f "$BUILD_CALLS" ]] && BUILD_COUNT="$(grep -c . "$BUILD_CALLS")"
check "dois workers no mesmo SHA constroem UMA vez" "1" "$BUILD_COUNT"
check_true "flutter build recebeu --profile" grep -q "build web --profile" "$BUILD_CALLS" 2>/dev/null
check_true "build publicado em \$E2E_WEB_CACHE_DIR/<sha>" test -f "$BUILD_CACHE/$HEAD_SHA/index.html"
if compgen -G "$BUILD_CACHE/.*.tmp*" >/dev/null; then
  echo "FAIL cache com diretório temporário órfão: $(compgen -G "$BUILD_CACHE/.*.tmp*" | tr '\n' ' ')"
  fails=$((fails + 1))
else
  echo "ok   nenhum build parcial (.tmp) sobrou no cache"
fi
check_true "worker 1 serve o build recém-cacheado" wait_http "http://localhost:$PORT_C1/"
check_true "worker 2 serve o mesmo build" wait_http "http://localhost:$PORT_C2/"
if grep -q "outro worker construiu" "$TMP/c2.log" 2>/dev/null; then
  echo "ok   segundo worker reaproveitou o build do primeiro"
else
  echo "nota: o segundo worker não logou reaproveitamento (não é falha)"
fi
run_web_stop "$RUNS_C1" "$PORT_C1" >/dev/null 2>&1
run_web_stop "$RUNS_C2" "$PORT_C2" >/dev/null 2>&1

# --- 5) E2E_WEB_MODE=dev preserva o caminho legado; modo inválido sai com 2 --------
echo "5) E2E_WEB_MODE: dev mantém 'flutter run -d web-server', valor inválido sai com 2"
mkdir -p "$TMP/bin-dev"
cat >"$TMP/bin-dev/flutter" <<'SH'
#!/usr/bin/env bash
# Stub do caminho legado: só registra os argumentos e morre (o web-start.sh reporta).
printf '%s\n' "$*" >"$FAKE_FLUTTER_ARGS"
exit 1
SH
chmod +x "$TMP/bin-dev/flutter"
PATH_PREFIX="$TMP/bin-dev"
DEV_ARGS_FILE="$TMP/flutter-dev.args"
RUNS_D="$TMP/runs-d"
PORT_D="$(free_port_avoid)"
CASE_EXTRA=("E2E_WEB_MODE=dev" "FAKE_FLUTTER_ARGS=$DEV_ARGS_FILE")
OUT_D="$(run_web_start "$RUNS_D" "$PORT_D" "$FRONT" 2>&1)"
RC_D=$?
CASE_EXTRA=()
check "dev: flutter morrendo no boot retorna 1" "1" "$RC_D"
check_true "dev: reporta o processo encerrado" grep -q "encerrou prematuramente" <<<"$OUT_D"
DEV_ARGS="$(cat "$DEV_ARGS_FILE" 2>/dev/null || true)"
check_true "dev: roda 'flutter run -d web-server'" \
  bash -c "[[ '$DEV_ARGS' == *'run -d web-server'* ]]"
check_true "dev: mantém --dart-define de BASE_URL/STORAGE_NAMESPACE/WEB_SEMANTICS" \
  bash -c "[[ '$DEV_ARGS' == *'--dart-define=BASE_URL='* && '$DEV_ARGS' == *'--dart-define=STORAGE_NAMESPACE='* && '$DEV_ARGS' == *'--dart-define=WEB_SEMANTICS=true'* ]]"
check_true "dev: mantém o --dart-define=DEV_API_KEY" \
  bash -c "[[ '$DEV_ARGS' == *'--dart-define=DEV_API_KEY=$ADMIN_KEY'* ]]"

PATH_PREFIX=""
CASE_EXTRA=("E2E_WEB_MODE=servidor")
OUT_E="$(run_web_start "$TMP/runs-e" "$PORT_D" "$FRONT" 2>&1)"
RC_E=$?
CASE_EXTRA=()
check "E2E_WEB_MODE inválido sai com 2" "2" "$RC_E"
check_true "mensagem do modo inválido cita E2E_WEB_MODE" grep -q "E2E_WEB_MODE inválido" <<<"$OUT_E"

if (( fails != 0 )); then
  echo "FAIL: web profile: $fails verificação(ões) falharam"
  exit 1
fi
echo "OK: web profile (cache por SHA, servidor estático, config injetado, dev legado)"
