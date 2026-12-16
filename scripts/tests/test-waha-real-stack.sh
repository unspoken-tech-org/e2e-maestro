#!/usr/bin/env bash
# Valida a integração do WAHA real (Docker) com a stack E2E sem baixar imagem:
# usa um docker de mentira no PATH (container simulado + /ping local) e um
# gradlew de mentira para provar o repasse das variáveis pelo api-start.sh.
#
# Uso:
#   bash workshop-e2e-stack/scripts/tests/test-waha-real-stack.sh
#
# Roda numa cópia temporária de scripts/ + .runs/, em portas livres, e encerra
# tudo ao final (trap EXIT). Nenhum container Docker real é tocado.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/waha-real-stack-test.XXXXXX")"
TEST_ROOT="$TMP/e2e"
FAKE_BIN="$TMP/bin"
FAKE_DOCKER_STATE="$TMP/docker-state"
FAKE_DOCKER_LOG="$TMP/docker.log"
FAKE_WAHA_SERVER="$FAKE_BIN/fake-waha-server.py"
FAKE_HEALTH_SERVER="$FAKE_BIN/fake-health-server.py"
API_ENV_DUMP="$TMP/api-env.txt"
CHECKS=0
ORPHAN_PIDS=()

mkdir -p "$TEST_ROOT" "$FAKE_BIN" "$FAKE_DOCKER_STATE/containers" "$FAKE_DOCKER_STATE/volumes"
cp -a "$REPO_ROOT/scripts" "$TEST_ROOT/scripts"
cp "$REPO_ROOT/.env.example" "$TEST_ROOT/.env.example"
rm -rf "$TEST_ROOT/scripts/__pycache__" "$TEST_ROOT/scripts/tests"

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

E2E_WAHA_PORT="$(free_port)"
E2E_API_PORT="$(free_port)"
export E2E_RUNS_DIR="$TEST_ROOT/.runs"
export E2E_WAHA_PORT E2E_API_PORT
export E2E_WAHA_SESSION="oficina"
export E2E_WAHA_API_KEY="waha-real-stack-test-key"
export E2E_WAHA_CONTAINER="workshop-e2e-stack-waha-test-$$"
export E2E_WAHA_VOLUME="${E2E_WAHA_CONTAINER}-sessions"
export E2E_WAHA_TIMEOUT_SEC=15
export E2E_API_TIMEOUT_SEC=15
export E2E_PHOTOS_STORAGE=0
export FAKE_DOCKER_STATE FAKE_DOCKER_LOG FAKE_WAHA_SERVER
export PATH="$FAKE_BIN:$PATH"
# Cinto e suspensório: mesmo que o fake falhe, nenhum docker real é alcançado.
export DOCKER_HOST="unix://$TMP/nenhum-docker-real.sock"
SCRIPTS="$TEST_ROOT/scripts"
WAHA_URL="http://127.0.0.1:$E2E_WAHA_PORT"
WAHA_ENV="$E2E_RUNS_DIR/waha-real.env"

mkdir -p "$E2E_RUNS_DIR"

ok() {
  CHECKS=$((CHECKS + 1))
  printf '  ok   %s\n' "$1"
}

fail() {
  printf '  FAIL %s\n' "$1" >&2
  exit 1
}

assert_contains() {
  local file="$1" expected="$2" label="$3"
  grep -Fq -- "$expected" "$file" || fail "$label (esperado: '$expected' em $file)"
}

cleanup() {
  bash "$SCRIPTS/api-stop.sh" >/dev/null 2>&1 || true
  bash "$SCRIPTS/waha-real-stop.sh" --wipe >/dev/null 2>&1 || true
  local pid_file pid
  for pid_file in "$FAKE_DOCKER_STATE"/containers/*/pid; do
    [[ -f "$pid_file" ]] || continue
    pid="$(cat "$pid_file" 2>/dev/null || true)"
    if [[ -n "$pid" ]]; then
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
  done
  for pid in "${ORPHAN_PIDS[@]:-}"; do
    [[ -n "$pid" ]] || continue
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Fake servers usados pelo docker/gradlew de mentira.
# ---------------------------------------------------------------------------
cat >"$FAKE_WAHA_SERVER" <<'PY'
import http.server
import sys


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{"message":"pong"}'
        status = 200 if self.path == "/ping" else 404
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY

cat >"$FAKE_HEALTH_SERVER" <<'PY'
import http.server
import sys


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{"status":"UP"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY

# ---------------------------------------------------------------------------
# docker de mentira: implementa só o subconjunto usado pelos scripts.
# ---------------------------------------------------------------------------
cat >"$FAKE_BIN/docker" <<'DOCKER'
#!/usr/bin/env bash
set -euo pipefail

STATE="${FAKE_DOCKER_STATE:?}"
LOG="${FAKE_DOCKER_LOG:?}"
SERVER="${FAKE_WAHA_SERVER:?}"
mkdir -p "$STATE/containers" "$STATE/volumes"
printf '%s\n' "$*" >>"$LOG"

die() {
  echo "fake-docker: $*" >&2
  exit 1
}

container_dir() { printf '%s/containers/%s\n' "$STATE" "$1"; }

# Docker real aceita nome ou ID; o stack-procs passa o ID curto nas operacoes.
resolve_container() {
  local ref="$1" dir name
  for dir in "$STATE"/containers/*; do
    [[ -d "$dir" ]] || continue
    name="$(basename "$dir")"
    if [[ "$name" == "$ref" || "$(cat "$dir/id" 2>/dev/null || true)" == "$ref" ]]; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 1
}

is_running() {
  [[ -f "$(container_dir "$1")/running" ]]
}

stop_container() {
  local dir="$1/containers/$2" pid
  [[ -f "$dir/pid" ]] || return 0
  pid="$(cat "$dir/pid")"
  if [[ -n "$pid" ]]; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.05
    done
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  fi
  rm -f "$dir/pid" "$dir/running"
}

cmd="${1:-}"
shift || true

case "$cmd" in
  info)
    exit 0
    ;;
  pull)
    exit 0
    ;;
  image)
    [[ "${1:-}" == "inspect" ]] || die "image subcommand: ${1:-}"
    exit 0
    ;;
  volume)
    sub="${1:-}"
    shift || true
    case "$sub" in
      create)
        [[ -n "${1:-}" ]] || die "volume create sem nome"
        : >"$STATE/volumes/$1"
        printf '%s\n' "$1"
        ;;
      inspect)
        [[ -f "$STATE/volumes/${1:-}" ]] || exit 1
        ;;
      rm)
        rm -f "$STATE/volumes/${1:-}"
        ;;
      *) die "volume subcommand: $sub" ;;
    esac
    exit 0
    ;;
  ps)
    filter=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --filter)
          filter="${2#name=}"
          shift 2
          ;;
        --format)
          shift 2
          ;;
        *) shift ;;
      esac
    done
    for dir in "$STATE"/containers/*; do
      [[ -d "$dir" ]] || continue
      name="$(basename "$dir")"
      if [[ -n "$filter" && ! "$name" =~ $filter ]]; then
        continue
      fi
      if is_running "$name"; then
        printf '%s|Up 1 second\n' "$(cat "$dir/id")"
      fi
    done
    exit 0
    ;;
  port)
    name="$(resolve_container "${1:-}")" || exit 1
    dir="$(container_dir "$name")"
    [[ -f "$dir/port" ]] || exit 1
    printf '127.0.0.1:%s\n' "$(cat "$dir/port")"
    exit 0
    ;;
  logs)
    while [[ $# -gt 1 ]]; do shift; done
    name="$(resolve_container "${1:-}")" || exit 1
    dir="$(container_dir "$name")"
    [[ -f "$dir/log" ]] || exit 1
    cat "$dir/log"
    exit 0
    ;;
  container)
    sub="${1:-}"
    shift || true
    case "$sub" in
      inspect)
        format=""
        name=""
        while [[ $# -gt 0 ]]; do
          case "$1" in
            -f|--format)
              format="$2"
              shift 2
              ;;
            *) name="$1"; shift ;;
          esac
        done
        name="$(resolve_container "$name")" || exit 1
        dir="$(container_dir "$name")"
        [[ -d "$dir" ]] || exit 1
        if [[ "$format" == "{{.State.Running}}" ]]; then
          if is_running "$name"; then printf 'true\n'; else printf 'false\n'; fi
        fi
        ;;
      *) die "container subcommand: $sub" ;;
    esac
    exit 0
    ;;
  run)
    name=""
    mapping=""
    volume=""
    image=""
    envs=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --name)
          name="$2"
          shift 2
          ;;
        -p)
          mapping="$2"
          shift 2
          ;;
        -v)
          volume="${2%%:*}"
          shift 2
          ;;
        -e)
          envs+=("$2")
          shift 2
          ;;
        --label|--stop-timeout)
          shift 2
          ;;
        -*)
          shift
          ;;
        *)
          image="$1"
          shift
          ;;
      esac
    done
    [[ -n "$name" ]] || die "run sem --name"
    [[ -n "$mapping" && -n "$image" ]] || die "run sem -p/imagem"
    dir="$(container_dir "$name")"
    mkdir -p "$dir"
    rm -f "$dir/running" "$dir/pid"
    port="${mapping#*:}"
    port="${port%%:*}"
    printf '%s\n' "$port" >"$dir/port"
    printf '%s\n' "$image" >"$dir/image"
    printf '%s\n' "$volume" >"$dir/volume"
    printf '%s\n' "${envs[@]}" >"$dir/env"
    {
      printf 'id=fake-%s\n' "$(date +%s%N)"
      printf 'mapping=%s\n' "$mapping"
      printf 'image=%s\n' "$image"
      printf 'volume=%s\n' "$volume"
    } >"$dir/meta"
    id="fake$(date +%s%N)"
    printf '%s\n' "$id" >"$dir/id"
    : >"$dir/log"
    if [[ -n "$volume" ]]; then : >"$STATE/volumes/$volume"; fi
    setsid python3 "$SERVER" "$port" >"$dir/log" 2>&1 &
    printf '%s\n' "$!" >"$dir/pid"
    for _ in $(seq 1 100); do
      if curl -fsS --max-time 1 "http://127.0.0.1:$port/ping" >/dev/null 2>&1; then
        break
      fi
      sleep 0.02
    done
    : >"$dir/running"
    printf '%s\n' "$id"
    exit 0
    ;;
  stop)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -t|--time) shift 2 ;;
        *) name="$1"; shift ;;
      esac
    done
    name="$(resolve_container "${name:-}")" || exit 1
    stop_container "$STATE" "$name"
    exit 0
    ;;
  rm)
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -f|--force) shift ;;
        *) name="$1"; shift ;;
      esac
    done
    [[ -n "${name:-}" ]] || die "rm sem nome"
    name="$(resolve_container "$name")" || exit 1
    stop_container "$STATE" "$name"
    rm -rf "$(container_dir "$name")"
    exit 0
    ;;
  *)
    die "comando nao suportado: $cmd"
    ;;
esac
DOCKER
chmod +x "$FAKE_BIN/docker"

# ---------------------------------------------------------------------------
# gradlew de mentira: grava o ambiente recebido e responde /actuator/health.
# ---------------------------------------------------------------------------
mkdir -p "$TMP/api"
cat >"$TMP/api/gradlew" <<'GRADLEW'
#!/usr/bin/env bash
set -euo pipefail
env | sort >"${API_ENV_DUMP:?}"
exec python3 "${FAKE_HEALTH_SERVER:?}" "${SERVER_PORT:?}"
GRADLEW
chmod +x "$TMP/api/gradlew"
export FAKE_HEALTH_SERVER API_ENV_DUMP

[[ "$(command -v docker)" == "$FAKE_BIN/docker" ]] ||
  fail "PATH nao resolveu o docker de mentira (veio $(command -v docker))"

healthy() { curl -fsS --max-time 1 "$WAHA_URL/ping" >/dev/null 2>&1; }
api_healthy() { curl -fsS --max-time 1 "http://127.0.0.1:$E2E_API_PORT/actuator/health" >/dev/null 2>&1; }

wait_healthy() {
  local _ deadline=$((SECONDS + 15))
  while (( SECONDS < deadline )); do
    healthy && return 0
    sleep 0.1
  done
  return 1
}

wait_down() {
  local _ deadline=$((SECONDS + 15))
  while (( SECONDS < deadline )); do
    healthy || return 0
    sleep 0.1
  done
  return 1
}

table_has() {
  awk -v comp="$1" -v port="$2" -v status="$3" '
    $1 == comp && $4 == port && index($0, status) { found = 1 }
    END { exit(found ? 0 : 1) }
  ' <<<"$4"
}

echo "== waha-real-start.sh / waha-real-stop.sh =="
start_help="$(bash "$SCRIPTS/waha-real-start.sh" --help 2>&1 || true)"
grep -q -- "--reset-sessions" <<<"$start_help" || fail "--help do start sem --reset-sessions"
grep -q "set -euo pipefail" <<<"$start_help" && fail "--help do start vazou o cabecalho do script"
stop_help="$(bash "$SCRIPTS/waha-real-stop.sh" --help 2>&1 || true)"
grep -q -- "--wipe" <<<"$stop_help" || fail "--help do stop sem --wipe"
grep -q "set -euo pipefail" <<<"$stop_help" && fail "--help do stop vazou o cabecalho do script"
ok "--help de start/stop documenta as flags sem vazar o script"

start_out="$(bash "$SCRIPTS/waha-real-start.sh")"
printf '%s\n' "$start_out"
wait_healthy || fail "WAHA real nao respondeu /ping apos waha-real-start.sh"
ok "waha-real-start.sh sobe o container e /ping responde"

[[ -f "$WAHA_ENV" ]] || fail "waha-real.env nao criado"
assert_contains "$WAHA_ENV" "WAHA_CONTAINER=$E2E_WAHA_CONTAINER" "waha-real.env sem container"
assert_contains "$WAHA_ENV" "WAHA_PORT=$E2E_WAHA_PORT" "waha-real.env sem porta"
ok "waha-real.env registra container/porta"

CTR_DIR="$FAKE_DOCKER_STATE/containers/$E2E_WAHA_CONTAINER"
[[ -f "$CTR_DIR/pid" ]] || fail "container simulado nao foi criado"
assert_contains "$CTR_DIR/meta" "mapping=127.0.0.1:$E2E_WAHA_PORT:3000" "bind nao foi restrito a 127.0.0.1"
assert_contains "$CTR_DIR/env" "WHATSAPP_API_KEY=$E2E_WAHA_API_KEY" "API key nao configurada no container"
assert_contains "$CTR_DIR/env" "WHATSAPP_DEFAULT_ENGINE=NOWEB" "engine NOWEB ausente"
assert_contains "$CTR_DIR/env" "WHATSAPP_START_SESSION=$E2E_WAHA_SESSION" "sessao inicial ausente"
ok "container recebe bind loopback, API key, engine NOWEB e sessao"

second_out="$(bash "$SCRIPTS/waha-real-start.sh")"
grep -q "ja esta rodando" <<<"$second_out" || fail "start nao foi idempotente: $second_out"
running_count="$(PATH="$FAKE_BIN:$PATH" docker ps --filter "name=^$E2E_WAHA_CONTAINER$" --format '{{.ID}}' | wc -l)"
[[ "$running_count" == "1" ]] || fail "start duplicou o container (running=$running_count)"
ok "waha-real-start.sh e idempotente"

reset_out="$(bash "$SCRIPTS/waha-real-start.sh" --reset-sessions)"
grep -q -- "--reset-sessions: parando o container" <<<"$reset_out" ||
  fail "start --reset-sessions nao recriou o container em execucao: $reset_out"
wait_healthy || fail "WAHA nao voltou apos --reset-sessions"
running_count="$(PATH="$FAKE_BIN:$PATH" docker ps --filter "name=^$E2E_WAHA_CONTAINER$" --format '{{.ID}}' | wc -l)"
[[ "$running_count" == "1" ]] || fail "--reset-sessions deixou $running_count containers"
ok "--reset-sessions recria o container em execucao"

echo
echo "== stack-procs.sh: deteccao e kill do container =="
listing="$(bash "$SCRIPTS/stack-procs.sh" list)"
printf '%s\n' "$listing"
table_has waha "$E2E_WAHA_PORT" "vivo (container)" "$listing" ||
  fail "stack-procs list nao detectou o container waha real"
ok "stack-procs.sh list detecta waha como container"

bash "$SCRIPTS/stack-procs.sh" kill waha
[[ ! -d "$CTR_DIR" ]] || fail "stack-procs kill waha nao removeu o container"
wait_down || fail "WAHA continua respondendo apos stack-procs kill waha"
[[ ! -f "$WAHA_ENV" ]] || fail "stack-procs kill waha nao removeu waha-real.env"
ok "stack-procs.sh kill waha encerra e remove o container"

bash "$SCRIPTS/waha-real-stop.sh" >/dev/null
ok "waha-real-stop.sh e seguro sem container ativo"

echo
echo "== volume de pareamento =="
bash "$SCRIPTS/waha-real-start.sh" >/dev/null
wait_healthy || fail "WAHA nao subiu para o teste de volume"
bash "$SCRIPTS/waha-real-stop.sh" >/dev/null
[[ -f "$FAKE_DOCKER_STATE/volumes/$E2E_WAHA_VOLUME" ]] ||
  fail "stop sem --wipe apagou o volume de pareamento"
ok "stop sem --wipe preserva o volume de pareamento"

bash "$SCRIPTS/waha-real-start.sh" >/dev/null
wait_healthy || fail "WAHA nao subiu para o teste de --wipe"
bash "$SCRIPTS/waha-real-stop.sh" --wipe >/dev/null
[[ ! -f "$FAKE_DOCKER_STATE/volumes/$E2E_WAHA_VOLUME" ]] || fail "--wipe nao apagou o volume"
ok "waha-real-stop.sh --wipe apaga o volume de pareamento"

echo
echo "== stack-up.sh: --help, --dry-run e travas de dev =="
help_out="$(bash "$SCRIPTS/stack-up.sh" --help 2>&1 || true)"
grep -q -- "--waha <modo>         none|mock|real" <<<"$help_out" || fail "--help sem --waha real"
grep -q -- "--whatsapp-redirect-to" <<<"$help_out" || fail "--help sem --whatsapp-redirect-to"
grep -q -- "--whatsapp-allowlist" <<<"$help_out" || fail "--help sem --whatsapp-allowlist"
ok "--help documenta --waha real e as travas de dev"

dry_out="$(bash "$SCRIPTS/stack-up.sh" --dry-run --waha real --whatsapp-redirect-to '(11) 98765-4321')"
grep -q "WAHA_MODE                  real" <<<"$dry_out" || fail "dry-run nao registrou --waha real"
grep -q "WHATSAPP_DEV_REDIRECT_TO   5511987654321" <<<"$dry_out" ||
  fail "dry-run nao normalizou o redirect"
grep -q "trava de dev               redirect" <<<"$dry_out" || fail "dry-run sem trava ativa"
ok "--dry-run --waha real --whatsapp-redirect-to normaliza e mostra a trava"

no_guard_out="$(bash "$SCRIPTS/stack-up.sh" --dry-run --waha real 2>&1)"
grep -q "AVISO: --waha real sem trava de dev" <<<"$no_guard_out" ||
  fail "dry-run sem trava nao avisou"
ok "--dry-run --waha real sem trava emite aviso"

allow_out="$(bash "$SCRIPTS/stack-up.sh" --dry-run --waha real --whatsapp-allowlist '11987654321, 21999998888')"
grep -q "WHATSAPP_DEV_ALLOWLIST     5511987654321,5521999998888" <<<"$allow_out" ||
  fail "dry-run nao normalizou a allowlist"
grep -q "allowlist (2 número(s))" <<<"$allow_out" || fail "dry-run nao contou a allowlist"
ok "--whatsapp-allowlist normaliza CSV e conta os numeros"

if bash "$SCRIPTS/stack-up.sh" --dry-run --waha real --whatsapp-redirect-to 123 >/dev/null 2>&1; then
  fail "--whatsapp-redirect-to invalido foi aceito"
fi
if bash "$SCRIPTS/stack-up.sh" --waha bogus >/dev/null 2>&1; then
  fail "--waha bogus foi aceito"
fi
echo "--waha mock --dry-run" >/dev/null
mock_out="$(bash "$SCRIPTS/stack-up.sh" --dry-run --waha mock)"
grep -q "WHATSAPP_PROVIDER          waha" <<<"$mock_out" || fail "mock nao ligou provider waha"
ok "modos invalidos falham e --waha mock continua funcionando"

echo
echo "== api-start.sh: repasse das variaveis e aviso da trava =="
export WHATSAPP_NOTIFICATIONS_ENABLED=true
export WHATSAPP_PROVIDER=waha
export WAHA_BASE_URL="$WAHA_URL"
export WAHA_SESSION="$E2E_WAHA_SESSION"
export WAHA_API_KEY="$E2E_WAHA_API_KEY"
export E2E_WAHA_MODE=real
export WHATSAPP_DEV_REDIRECT_TO=5511987654321
export WHATSAPP_DEV_ALLOWLIST=

api_out="$(bash "$SCRIPTS/api-start.sh" "$TMP/api" 2>&1)"
printf '%s\n' "$api_out"
api_healthy || fail "API falsa nao respondeu /actuator/health"
grep -q "trava de dev: todo envio e redirecionado para 5511987654321" <<<"$api_out" ||
  fail "api-start nao anunciou a trava de redirect"
assert_contains "$API_ENV_DUMP" "WHATSAPP_DEV_REDIRECT_TO=5511987654321" "redirect nao chegou ao bootRun"
assert_contains "$API_ENV_DUMP" "WHATSAPP_DEV_ALLOWLIST=" "allowlist vazia nao chegou ao bootRun"
assert_contains "$API_ENV_DUMP" "WHATSAPP_PROVIDER=waha" "provider nao chegou ao bootRun"
assert_contains "$API_ENV_DUMP" "WAHA_BASE_URL=$WAHA_URL" "WAHA_BASE_URL nao chegou ao bootRun"
assert_contains "$API_ENV_DUMP" "WAHA_API_KEY=$E2E_WAHA_API_KEY" "WAHA_API_KEY nao chegou ao bootRun"
ok "api-start.sh repassa WHATSAPP_DEV_* e WAHA_* ao bootRun"

bash "$SCRIPTS/api-stop.sh" >/dev/null
api_healthy && fail "API falsa continua no ar apos api-stop.sh"
ok "api-stop.sh encerra a API falsa"

export WHATSAPP_DEV_REDIRECT_TO=
export WHATSAPP_DEV_ALLOWLIST=
no_guard_api_out="$(bash "$SCRIPTS/api-start.sh" "$TMP/api" 2>&1)"
printf '%s\n' "$no_guard_api_out"
grep -q "WAHA real SEM trava de dev" <<<"$no_guard_api_out" ||
  fail "api-start nao alertou WAHA real sem trava"
ok "api-start.sh alerta WAHA real sem trava de dev"
bash "$SCRIPTS/api-stop.sh" >/dev/null
api_healthy && fail "API falsa continua no ar ao final"
ok "nenhuma API de teste ficou rodando"

echo
echo "OK: $CHECKS verificacoes do WAHA real/stack passaram."
