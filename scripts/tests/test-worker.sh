#!/usr/bin/env bash
# Testa a stack isolada de um worker (scripts/worker.sh, WORKS-156) contra
# Postgres/S3/API reais, sem subir nem derrubar containers (use db-up.sh antes).
#
# Uso:
#   bash workshop-e2e-stack/scripts/tests/test-worker.sh
#
# Roda numa cópia temporária de scripts/ + db/ em .runs próprio. Limpa tudo ao
# final (inclusive quando falha), mas preserva uma stack normal (workshop_db /
# e2e-photos-w1) que já estivesse no ar.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/worker-test.XXXXXX")"
TEST_ROOT="$TMP/e2e"
SCRIPTS="$TEST_ROOT/scripts"
RUNS_ROOT="$TEST_ROOT/.runs"
NORMAL_RUNS="$TMP/normal-runs"
CHECKS=0
AUX_PIDS=()
NORMAL_STARTED=0
NORMAL_TABLE="worker_test_marker_$$"
NORMAL_TOKEN="normal-$$-$(date +%s)"
NORMAL_KEY="worker-test-$NORMAL_TOKEN.txt"
NORMAL_API_PID=""
NORMAL_PROXY_PID=""
NORMAL_API_PORT=""
NORMAL_PROXY_PORT=""
NORMAL_WEB_PORT=""
NORMAL_WAHA_PORT=""

DB_HOST="${E2E_DB_HOST:-127.0.0.1}"
DB_PORT="${E2E_DB_PORT:-5545}"
DB_USER="${E2E_DB_USER:-workshop_admin}"
DB_PASS="${E2E_DB_PASSWORD:-pass}"
S3_HOST="${E2E_S3_HOST:-127.0.0.1}"
S3_PORT="${E2E_S3_PORT:-7070}"
S3_REGION="${E2E_S3_REGION:-us-east-1}"
S3_ACCESS="${E2E_S3_ACCESS_KEY:-e2e-photos-test-access}"
S3_SECRET="${E2E_S3_SECRET_KEY:-e2e-photos-test-secret-0123456789}"
S3_BASE="http://$S3_HOST:$S3_PORT"

mkdir -p "$TEST_ROOT"
cp -a "$REPO_ROOT/scripts" "$TEST_ROOT/scripts"
cp -a "$REPO_ROOT/db" "$TEST_ROOT/db"
cp "$REPO_ROOT/.env.example" "$TEST_ROOT/.env.example"
rm -rf "$SCRIPTS/__pycache__" "$SCRIPTS/tests"

export API_DIR
if [[ -z "${API_DIR:-}" ]]; then
  API_DIR="$(cd "$REPO_ROOT/../workshop_rest_api" && pwd -P)"
fi
API_DIR="$(cd "$API_DIR" && pwd -P)"

ok() {
  CHECKS=$((CHECKS + 1))
  printf '  ok   %s\n' "$1"
}

fail() {
  printf '  FAIL %s\n' "$1" >&2
  exit 1
}

admin_psql() {
  PGCONNECT_TIMEOUT=5 PGPASSWORD="$DB_PASS" psql \
    -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres \
    -v ON_ERROR_STOP=1 "$@"
}

app_psql() { # <db> <sql>
  local db="$1" sql="$2"
  PGCONNECT_TIMEOUT=5 PGPASSWORD="$DB_PASS" psql \
    -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$db" \
    -v ON_ERROR_STOP=1 -tAc "$sql"
}

s3_get() { # <path> <out>
  curl -sS -o "$2" -w '%{http_code}' --max-time 10 \
    --aws-sigv4 "aws:amz:${S3_REGION}:s3" \
    --user "${S3_ACCESS}:${S3_SECRET}" \
    -X GET "${S3_BASE}$1" 2>/dev/null || true
}

s3_status() { # <method> <path> [curl args...]
  local method="$1" path="$2"
  shift 2
  curl -sS -o /dev/null -w '%{http_code}' --max-time 10 \
    --aws-sigv4 "aws:amz:${S3_REGION}:s3" \
    --user "${S3_ACCESS}:${S3_SECRET}" \
    -X "$method" "$@" "${S3_BASE}${path}" 2>/dev/null || true
}

direct_bucket_remove() { # <bucket>
  local bucket="$1" tmp_xml tmp_keys token="" code key is_trunc next_token
  [[ "$(s3_status HEAD "/$bucket")" == "200" ]] || return 0
  tmp_xml="$(mktemp)"
  tmp_keys="$(mktemp)"
  : >"$tmp_keys"
  while :; do
    local query="list-type=2&max-keys=1000&encoding-type=url"
    [[ -n "$token" ]] && query+="&continuation-token=$token"
    code="$(s3_get "/$bucket?$query" "$tmp_xml")"
    if [[ "$code" != "200" ]]; then
      rm -f "$tmp_xml" "$tmp_keys"
      return 1
    fi
    IFS=$'\t' read -r is_trunc next_token < <(python3 - "$tmp_xml" "$tmp_keys" <<'PY'
import sys
import urllib.parse
import xml.etree.ElementTree as ET

root = ET.parse(sys.argv[1]).getroot()
ns = {"s": "http://s3.amazonaws.com/doc/2006-03-01/"}
trunc = (root.findtext("s:IsTruncated", default="false", namespaces=ns) or "").lower() == "true"
token = root.findtext("s:NextContinuationToken", default="", namespaces=ns) or ""
with open(sys.argv[2], "a", encoding="utf-8") as f:
    for item in root.findall("s:Contents", ns):
        key = item.findtext("s:Key", default="", namespaces=ns)
        f.write(urllib.parse.quote(urllib.parse.unquote_plus(key), safe="/") + "\n")
print("%s\t%s" % ("true" if trunc else "false", urllib.parse.quote(token, safe="")))
PY
)
    if [[ "$is_trunc" == "true" ]]; then
      [[ -n "$next_token" ]] || { rm -f "$tmp_xml" "$tmp_keys"; return 1; }
      token="$next_token"
    else
      break
    fi
  done
  while IFS= read -r key; do
    [[ -n "$key" ]] || continue
    s3_status DELETE "/$bucket/$key" >/dev/null
  done <"$tmp_keys"
  rm -f "$tmp_xml" "$tmp_keys"
  [[ "$(s3_status DELETE "/$bucket")" =~ ^(200|204|404)$ ]]
}

# --- ambiente/limpeza --------------------------------------------------------
normal_run() {
  env API_DIR="$API_DIR" E2E_RUNS_DIR="$NORMAL_RUNS" E2E_DB_NAME=workshop_db \
    E2E_S3_BUCKET=e2e-photos-w1 E2E_USE_PORTLESS=0 E2E_PORTLESS=0 \
    E2E_API_PORT="$NORMAL_API_PORT" E2E_PROXY_PORT="$NORMAL_PROXY_PORT" \
    E2E_WEB_PORT="$NORMAL_WEB_PORT" E2E_WAHA_PORT="$NORMAL_WAHA_PORT" \
    E2E_PHOTOS_STORAGE=1 E2E_DB_HOST="$DB_HOST" E2E_DB_PORT="$DB_PORT" \
    E2E_DB_USER="$DB_USER" E2E_DB_PASSWORD="$DB_PASS" \
    E2E_S3_HOST="$S3_HOST" E2E_S3_PORT="$S3_PORT" E2E_S3_REGION="$S3_REGION" \
    E2E_S3_ACCESS_KEY="$S3_ACCESS" E2E_S3_SECRET_KEY="$S3_SECRET" \
    "$@"
}

cleanup() {
  local rc=$? k db owner bucket p pgid
  trap - EXIT
  set +e
  for p in "${AUX_PIDS[@]}"; do
    pgid="$(ps -o pgid= -p "$p" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "$pgid" && "$pgid" == "$p" ]]; then
      kill -KILL -- "-$p" 2>/dev/null || true
    else
      kill -KILL "$p" 2>/dev/null || true
    fi
  done
  if [[ "$NORMAL_STARTED" == "1" ]]; then
    normal_run bash "$SCRIPTS/proxy-stop.sh" >/dev/null 2>&1 || true
    normal_run bash "$SCRIPTS/api-stop.sh" >/dev/null 2>&1 || true
    if [[ -n "$NORMAL_PROXY_PID" ]]; then
      kill -TERM -- "-$NORMAL_PROXY_PID" 2>/dev/null || true
    fi
    if [[ -n "$NORMAL_API_PID" ]]; then
      kill -TERM -- "-$NORMAL_API_PID" 2>/dev/null || true
    fi
    PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d workshop_db \
      -v ON_ERROR_STOP=1 -c "DROP TABLE IF EXISTS \"$NORMAL_TABLE\";" >/dev/null 2>&1 || true
    s3_status DELETE "/e2e-photos-w1/$NORMAL_KEY" >/dev/null 2>&1 || true
  fi
  for k in 1 2 3; do
    env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" down "$k" >/dev/null 2>&1 || true
  done
  for k in 1 2 3; do
    db="workshop_db_w$k"
    bucket="e2e-photos-patrol-w$k"
    owner=""
    if [[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = '$db'" 2>/dev/null || true)" == "1" ]]; then
      owner="$(admin_psql -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = '$db'" 2>/dev/null || true)"
      if [[ -n "$owner" && "$owner" != "$TMP"/* ]]; then
        continue
      fi
    fi
    direct_bucket_remove "$bucket" >/dev/null 2>&1 || true
    if [[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = '$db'" 2>/dev/null || true)" == "1" ]]; then
      admin_psql -c "DROP DATABASE \"$db\" WITH (FORCE);" >/dev/null 2>&1 || true
    fi
  done
  [[ -n "${KEEP_TMP:-}" ]] || rm -rf "$TMP"
  exit "$rc"
}
trap cleanup EXIT

if ! command -v docker >/dev/null 2>&1 ||
  ! grep -qx 'workshop-e2e-stack-db' <<<"$(docker ps --format '{{.Names}}' 2>/dev/null || true)" ||
  ! grep -qx 'workshop-e2e-stack-s3' <<<"$(docker ps --format '{{.Names}}' 2>/dev/null || true)"; then
  echo "FAIL: containers workshop-e2e-stack-db e workshop-e2e-stack-s3 precisam estar no ar; rode: bash $REPO_ROOT/scripts/db-up.sh" >&2
  exit 1
fi
if ! PGCONNECT_TIMEOUT=5 PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres -tAc 'SELECT 1' >/dev/null 2>&1; then
  echo "FAIL: Postgres E2E inacessível em $DB_HOST:$DB_PORT; rode: bash $REPO_ROOT/scripts/db-up.sh" >&2
  exit 1
fi
if ! curl -sS -o /dev/null --max-time 3 "$S3_BASE/" 2>/dev/null; then
  echo "FAIL: gateway S3 inacessível em $S3_BASE; rode: bash $REPO_ROOT/scripts/db-up.sh" >&2
  exit 1
fi
[[ -x "$API_DIR/gradlew" ]] || { echo "FAIL: API_DIR inválido: $API_DIR" >&2; exit 1; }

worker_up() {
  local k="$1"
  env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" up "$k"
}

worker_down() {
  local k="$1"
  env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" down "$k"
}

worker_env_file() { printf '%s\n' "$RUNS_ROOT/workers/w$1/worker.env"; }

worker_exec() { # <k> <cmd...>
  local k="$1"
  shift
  (
    # shellcheck disable=SC1090
    source "$RUNS_ROOT/workers/w$k/worker.env"
    "$@"
  )
}

untrack_aux() {
  local pid="$1" p
  local -a keep=()
  for p in "${AUX_PIDS[@]}"; do
    [[ "$p" == "$pid" ]] || keep+=("$p")
  done
  AUX_PIDS=("${keep[@]}")
}

worker_var() { # <k> <var>
  local k="$1" var="$2"
  (
    # shellcheck disable=SC1090
    source "$RUNS_ROOT/workers/w$k/worker.env"
    printf '%s' "${!var}"
  )
}

worker_psql() { # <k> <sql>
  local k="$1" sql="$2"
  (
    # shellcheck disable=SC1090
    source "$RUNS_ROOT/workers/w$k/worker.env"
    PGCONNECT_TIMEOUT=5 PGPASSWORD="$E2E_DB_PASSWORD" psql \
      -h "$E2E_DB_HOST" -p "$E2E_DB_PORT" -U "$E2E_DB_USER" -d "$E2E_DB_NAME" \
      -v ON_ERROR_STOP=1 -tAc "$sql"
  )
}

port_listening() {
  local out
  out="$(ss -tln "sport = :$1" 2>/dev/null | tail -n +2 || true)"
  [[ -n "$out" ]]
}

worker_proc_count() { # <k>
  local want="$TEST_ROOT/.runs/workers/w$1" pid cmd count=0
  for d in /proc/[0-9]*; do
    [[ -d "$d" ]] || continue
    pid="${d##*/}"
    [[ -r "$d/environ" ]] || continue
    if grep -qxF "E2E_RUNS_DIR=$want" <<<"$(tr '\0' '\n' 2>/dev/null <"$d/environ" || true)"; then
      cmd="$(tr '\0' ' ' 2>/dev/null <"$d/cmdline" || true)"
      case "$cmd" in
        *waha-mock.py*|*proxy.py*|*java*|*gradle*|*bootRun*) count=$((count + 1)) ;;
      esac
    fi
  done
  printf '%s\n' "$count"
}

verify_api_healthy() { # <port>
  curl -fsS --max-time 3 "http://127.0.0.1:$1/actuator/health" >/dev/null 2>&1
}

api_process_env() { # <k>
  tr '\0' '\n' 2>/dev/null <"/proc/$(cat "$RUNS_ROOT/workers/w$1/api.pid")/environ"
}

assert_worker_clean() { # <k>
  local k="$1"
  [[ "$(worker_proc_count "$k")" == "0" ]] || fail "worker w$k deixou processo vivo"
  [[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w$k'")" != "1" ]] ||
    fail "worker w$k deixou banco workshop_db_w$k"
  [[ "$(s3_status HEAD "/e2e-photos-patrol-w$k")" != "200" ]] ||
    fail "worker w$k deixou bucket e2e-photos-patrol-w$k"
  [[ ! -e "$RUNS_ROOT/workers/w$k/worker.env" ]] || fail "worker w$k deixou worker.env"
}

wait_path() { # <arquivo> <tentativas>
  local i
  for ((i = 0; i < $2; i++)); do
    [[ -e "$1" ]] && return 0
    sleep 0.05
  done
  return 1
}

BG_RUNNER_PID=""
RUNNER_UP="$TMP/run_up_bg.sh"
cat >"$RUNNER_UP" <<'EOF'
#!/usr/bin/env bash
trap '' INT TERM
bash "$1" up "$2" &
echo $! >"$3"
wait $!
EOF
chmod +x "$RUNNER_UP"

start_bg_up() { # <k> <log> <pidfile>
  local k="$1" log="$2" pidfile="$3"
  env --default-signal=INT,TERM setsid bash "$RUNNER_UP" "$SCRIPTS/worker.sh" "$k" "$pidfile" \
    >"$log" 2>&1 &
  BG_RUNNER_PID=$!
  AUX_PIDS+=("$BG_RUNNER_PID")
  wait_path "$pidfile" 200 || fail "runner não iniciou o up $k"
  wait_path "$RUNS_ROOT/workers/w$k/api.pid" 1200 || {
    cat "$log" >&2
    fail "up $k não chegou a iniciar a API antes do sinal"
  }
}

finish_bg_runner() {
  local rc=0
  wait "$BG_RUNNER_PID" 2>/dev/null || rc=$?
  untrack_aux "$BG_RUNNER_PID"
  BG_RUNNER_PID=""
  return "$rc"
}

verify_pool_limit() { # <k> <expected>
  local k="$1" expected="$2" db port locker max=0 c c2
  local -a curls=()
  db="$(worker_var "$k" E2E_DB_NAME)"
  port="$(worker_var "$k" E2E_API_PORT)"
  PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$db" \
    -q -v ON_ERROR_STOP=1 -c "BEGIN; LOCK TABLE api_keys IN ACCESS EXCLUSIVE MODE; SELECT pg_sleep(25); COMMIT;" \
    >/dev/null 2>&1 &
  locker=$!
  AUX_PIDS+=("$locker")
  local locked=0
  for _ in $(seq 1 100); do
    c="$(PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d "$db" \
      -tAc "SELECT count(*) FROM pg_locks l JOIN pg_class c ON l.relation = c.oid WHERE c.relname = 'api_keys' AND l.mode = 'AccessExclusiveLock' AND l.granted" 2>/dev/null || true)"
    if [[ "$c" == "1" ]]; then
      locked=1
      break
    fi
    sleep 0.1
  done
  if [[ "$locked" != "1" ]]; then
    kill "$locker" 2>/dev/null || true
    wait "$locker" 2>/dev/null || true
    fail "não consegui travar api_keys do w$k para medir o pool"
  fi
  for _ in $(seq 1 20); do
    curl -s -o /dev/null --max-time 10 -X POST \
      -H 'X-API-Key: workshop-e2e-stack-admin-key-synthetic-0001' \
      -H 'Content-Type: application/json' \
      -d '{"appVersion":"e2e-pool-test"}' \
      "http://127.0.0.1:$port/api/auth/token" &
    curls+=("$!")
  done
  for _ in $(seq 1 120); do
    c="$(PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres \
      -tAc "SELECT count(*) FROM pg_stat_activity WHERE datname = '$db' AND wait_event_type = 'Lock' AND query ILIKE '%api_keys%'" 2>/dev/null || true)"
    [[ "$c" =~ ^[0-9]+$ ]] || c=0
    (( c > max )) && max=$c
    if (( c >= expected )); then
      sleep 0.5
      c2="$(PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d postgres \
        -tAc "SELECT count(*) FROM pg_stat_activity WHERE datname = '$db' AND wait_event_type = 'Lock' AND query ILIKE '%api_keys%'" 2>/dev/null || true)"
      [[ "$c2" =~ ^[0-9]+$ ]] || c2=0
      (( c2 > max )) && max=$c2
      break
    fi
    sleep 0.1
  done
  kill "$locker" 2>/dev/null || true
  wait "$locker" 2>/dev/null || true
  untrack_aux "$locker"
  for p in "${curls[@]}"; do
    wait "$p" 2>/dev/null || true
  done
  [[ "$max" == "$expected" ]] ||
    fail "worker w$k: pool Hikari deveria limitar a $expected conexões simultâneas, medido max=$max"
  ok "w$k: pool Hikari real limitado a $expected conexões (medido no Postgres sob carga)"
}

start_normal_stack() {
  free_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
  }
  NORMAL_API_PORT="$(free_port)"
  NORMAL_PROXY_PORT="$(free_port)"
  NORMAL_WEB_PORT="$(free_port)"
  NORMAL_WAHA_PORT="$(free_port)"
  NORMAL_STARTED=1
  normal_run bash "$SCRIPTS/s3-bucket.sh" e2e-photos-w1 >/dev/null
  normal_run bash "$SCRIPTS/api-start.sh" >"$TMP/normal-api.log" 2>&1 || {
    cat "$TMP/normal-api.log" >&2
    fail "não subi a API da stack normal"
  }
  normal_run bash "$SCRIPTS/proxy-start.sh" >"$TMP/normal-proxy.log" 2>&1 || {
    cat "$TMP/normal-proxy.log" >&2
    fail "não subi o proxy da stack normal"
  }
  NORMAL_API_PID="$(cat "$NORMAL_RUNS/api.pid")"
  NORMAL_PROXY_PID="$(cat "$NORMAL_RUNS/proxy.pid")"
  verify_api_healthy "$NORMAL_API_PORT" || fail "API da stack normal não saudável"
  port_listening "$NORMAL_PROXY_PORT" || fail "proxy da stack normal não está no ar"
  PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d workshop_db \
    -v ON_ERROR_STOP=1 -q \
    -c "CREATE TABLE IF NOT EXISTS \"$NORMAL_TABLE\" (token text PRIMARY KEY);" \
    -c "INSERT INTO \"$NORMAL_TABLE\" (token) VALUES ('$NORMAL_TOKEN') ON CONFLICT DO NOTHING;" >/dev/null
  local code
  code="$(s3_status PUT "/e2e-photos-w1/$NORMAL_KEY" --data-binary "$NORMAL_TOKEN")"
  [[ "$code" == "200" || "$code" == "201" ]] || fail "não gravei objeto no bucket normal (HTTP $code)"
  [[ "$(s3_status HEAD "/e2e-photos-w1/$NORMAL_KEY")" == "200" ]] || fail "objeto do bucket normal não aparece"
}

echo "== preparação: stack normal em outro E2E_RUNS_DIR =="
start_normal_stack
ok "stack normal no ar (DB workshop_db, bucket e2e-photos-w1, API/proxy próprios)"

echo
echo "== 1. up 1 e up 2 em paralelo (com vazamento de WhatsApp/portless no chamador) =="
leak_env=(
  env API_DIR="$API_DIR"
  WHATSAPP_NOTIFICATIONS_ENABLED=true WHATSAPP_PROVIDER=waha
  WAHA_BASE_URL=http://127.0.0.1:9 WAHA_SESSION=leak WAHA_API_KEY=leak
  WHATSAPP_DEV_ALLOWLIST=5511999999999 E2E_PORTLESS=1 E2E_USE_PORTLESS=1
  E2E_API_LOG_FILE=/tmp/leak-api.log E2E_CORS_EXTRA_ORIGINS=http://leak.example
  E2E_ADMIN_API_KEY=caller-leak-admin
)
up1_log="$TMP/up1.log"
up2_log="$TMP/up2.log"
( "${leak_env[@]}" bash "$SCRIPTS/worker.sh" up 1 >"$up1_log" 2>&1 ) &
p1=$!
( "${leak_env[@]}" bash "$SCRIPTS/worker.sh" up 2 >"$up2_log" 2>&1 ) &
p2=$!
rc1=0
rc2=0
wait "$p1" || rc1=$?
wait "$p2" || rc2=$?
if (( rc1 != 0 )); then cat "$up1_log" >&2; fail "up 1 falhou (rc=$rc1)"; fi
if (( rc2 != 0 )); then cat "$up2_log" >&2; fail "up 2 falhou (rc=$rc2)"; fi
api_sha="$(git -C "$API_DIR" rev-parse HEAD)"
grep -qF "$API_DIR" "$up1_log" || fail "up 1 não imprimiu o diretório da API"
grep -qF "$api_sha" "$up1_log" || fail "up 1 não imprimiu o SHA da API"
grep -qF "$api_sha" "$up2_log" || fail "up 2 não imprimiu o SHA da API"
ok "dois up simultâneos retornaram 0 e imprimiram API_DIR + SHA"

for k in 1 2; do
  [[ "$(worker_var "$k" E2E_WORKER)" == "$k" ]] || fail "w$k: E2E_WORKER incorreto"
  [[ "$(worker_var "$k" E2E_RUNS_DIR)" == "$TEST_ROOT/.runs/workers/w$k" ]] || fail "w$k: E2E_RUNS_DIR incorreto"
  [[ "$(worker_var "$k" E2E_DB_NAME)" == "workshop_db_w$k" ]] || fail "w$k: E2E_DB_NAME incorreto"
  [[ "$(worker_var "$k" E2E_S3_BUCKET)" == "e2e-photos-patrol-w$k" ]] || fail "w$k: E2E_S3_BUCKET incorreto"
  [[ "$(worker_var "$k" E2E_USE_PORTLESS)" == "0" ]] || fail "w$k: E2E_USE_PORTLESS deveria ser 0"
  [[ "$(worker_var "$k" SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE)" == "10" ]] ||
    fail "w$k: SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE deveria ser 10"
  [[ "$(worker_var "$k" API_DIR)" == "$API_DIR" ]] || fail "w$k: API_DIR não foi resolvido no up"
  base=$((18100 + (k - 1) * 100))
  for var in E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT; do
    val="$(worker_var "$k" "$var")"
    if ! [[ "$val" =~ ^[0-9]+$ ]] || (( val < base || val > base + 99 )); then
      fail "w$k: $var=$val fora da faixa $base..$((base + 99))"
    fi
  done
done
[[ "$(worker_var 1 E2E_API_PORT)" != "$(worker_var 2 E2E_API_PORT)" ]] || fail "portas de API colidiram"
[[ "$(worker_var 1 E2E_PROXY_PORT)" != "$(worker_var 2 E2E_PROXY_PORT)" ]] || fail "portas de proxy colidiram"
[[ "$(worker_var 1 E2E_WEB_PORT)" != "$(worker_var 2 E2E_WEB_PORT)" ]] || fail "portas web colidiram"
[[ "$(worker_var 1 E2E_WAHA_PORT)" != "$(worker_var 2 E2E_WAHA_PORT)" ]] || fail "portas WAHA colidiram"
ok "worker.env exporta os valores fixos e as portas livres de cada faixa"

# vars herdadas não vazam para o ambiente do worker nem para a API
[[ "$(worker_var 1 E2E_PORTLESS)" == "0" ]] || fail "w1: E2E_PORTLESS herdado vazou"
leak_check="$(bash -c '
  set -euo pipefail
  export WHATSAPP_NOTIFICATIONS_ENABLED=true WHATSAPP_PROVIDER=waha
  export WAHA_BASE_URL=http://127.0.0.1:9 WAHA_SESSION=leak WAHA_API_KEY=leak
  export WHATSAPP_DEV_ALLOWLIST=5511999999999 E2E_PORTLESS=1
  export E2E_API_LOG_FILE=/tmp/leak-api.log E2E_CORS_EXTRA_ORIGINS=http://leak.example
  export E2E_ADMIN_API_KEY=caller-leak-admin
  source "$1"
  [[ "${WHATSAPP_PROVIDER:-}" == noop && "${WHATSAPP_NOTIFICATIONS_ENABLED:-}" == false ]] || exit 10
  [[ -z "${WAHA_BASE_URL:-}" && -z "${WAHA_SESSION:-}" && -z "${WAHA_API_KEY:-}" ]] || exit 12
  [[ -z "${WHATSAPP_DEV_ALLOWLIST:-}" ]] || exit 13
  [[ -z "${E2E_API_LOG_FILE:-}" && -z "${E2E_CORS_EXTRA_ORIGINS:-}" && -z "${E2E_ADMIN_API_KEY:-}" ]] || exit 15
  [[ "$E2E_PORTLESS" == "0" && "$E2E_USE_PORTLESS" == "0" ]] || exit 14
' _ "$(worker_env_file 1)" || fail "worker.env deixou vazar var de WhatsApp/portless/credencial do chamador")"
: "$leak_check"
for k in 1 2; do
  [[ "$(stat -c %a "$(worker_env_file "$k")")" == "600" ]] || fail "w$k: worker.env deveria ter modo 600"
  ! grep -q '_E2E_WORKER_SIGNAL_RESET' "$(worker_env_file "$k")" || fail "w$k: guard do reexec vazou para worker.env"
  api_env="$(api_process_env "$k")"
  grep -qx 'WHATSAPP_PROVIDER=noop' <<<"$api_env" || fail "w$k: API subiu com WHATSAPP_PROVIDER vazado"
  grep -qx 'WHATSAPP_NOTIFICATIONS_ENABLED=false' <<<"$api_env" || fail "w$k: API com notificação WhatsApp vazada"
  grep -qx 'WAHA_BASE_URL=' <<<"$api_env" || fail "w$k: WAHA_BASE_URL vazou para a API"
  grep -qx 'SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE=10' <<<"$api_env" ||
    fail "w$k: API não herdou SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE=10"
  ! grep -q '_E2E_WORKER_SIGNAL_RESET' <<<"$api_env" || fail "w$k: guard do reexec vazou para a API"
done
ok "WhatsApp/portless/credenciais herdados não vazaram; worker.env modo 600"

for k in 1 2; do
  port="$(worker_var "$k" E2E_API_PORT)"
  proxy_port="$(worker_var "$k" E2E_PROXY_PORT)"
  verify_api_healthy "$port" || fail "w$k: API não saudável na porta $port"
  port_listening "$proxy_port" || fail "w$k: proxy não está no ar na porta $proxy_port"
  pid="$(cat "$RUNS_ROOT/workers/w$k/api.pid")"
  kill -0 "$pid" 2>/dev/null || fail "w$k: PID da API não está vivo"
  owner="$(admin_psql -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = 'workshop_db_w$k'")"
  [[ "$owner" == "$TEST_ROOT/.runs/workers/w$k" ]] || fail "w$k: COMMENT do banco deveria ser o E2E_RUNS_DIR (veio '$owner')"
  [[ "$(s3_status HEAD "/e2e-photos-patrol-w$k")" == "200" ]] || fail "w$k: bucket e2e-photos-patrol-w$k não existe"
done
ok "duas APIs saudáveis, proxies no ar, bancos e buckets distintos"

verify_pool_limit 1 10
verify_pool_limit 2 10

echo
echo "== 2. isolamento de dados e db-seed.sh --reset =="
worker_exec 1 bash "$SCRIPTS/db-seed.sh" --reset >"$TMP/seed1.log" 2>&1 || {
  cat "$TMP/seed1.log" >&2
  fail "db-seed --reset no w1 falhou"
}
worker_exec 2 bash "$SCRIPTS/db-seed.sh" --reset >"$TMP/seed2.log" 2>&1 || {
  cat "$TMP/seed2.log" >&2
  fail "db-seed --reset no w2 falhou"
}
marker1="W1_MARKER_$$"
marker2="W2_MARKER_$$"
worker_exec 1 bash "$SCRIPTS/sql.sh" "INSERT INTO types (type) VALUES ('$marker1');" >/dev/null
worker_exec 2 bash "$SCRIPTS/sql.sh" "INSERT INTO types (type) VALUES ('$marker2');" >/dev/null
[[ "$(worker_psql 1 "SELECT count(*) FROM types WHERE type = '$marker1'")" == "1" ]] || fail "w1: marcador não foi gravado"
[[ "$(worker_psql 2 "SELECT count(*) FROM types WHERE type = '$marker1'")" == "0" ]] || fail "dado do w1 apareceu no w2"
[[ "$(worker_psql 2 "SELECT count(*) FROM types WHERE type = '$marker2'")" == "1" ]] || fail "w2: marcador não foi gravado"
[[ "$(worker_psql 1 "SELECT count(*) FROM types WHERE type = '$marker2'")" == "0" ]] || fail "dado do w2 apareceu no w1"
worker_exec 1 bash "$SCRIPTS/db-seed.sh" --reset >"$TMP/seed1-reset.log" 2>&1 || {
  cat "$TMP/seed1-reset.log" >&2
  fail "db-seed --reset no w1 falhou"
}
[[ "$(worker_psql 1 "SELECT count(*) FROM types WHERE type = '$marker1'")" == "0" ]] ||
  fail "db-seed --reset no w1 não limpou o marcador do w1"
[[ "$(worker_psql 2 "SELECT count(*) FROM types WHERE type = '$marker2'")" == "1" ]] ||
  fail "db-seed --reset no w1 alterou os dados do w2"
[[ "$(worker_psql 2 "SELECT count(*) FROM types WHERE type = '$marker1'")" == "0" ]] ||
  fail "dado do w1 reapareceu no w2 após reset"
ok "dados isolados por banco; --reset em um não afeta o outro"

echo
echo "== 3. proxy-mode.sh 502 no w1 não afeta o w2 =="
proxy1="$(worker_var 1 E2E_PROXY_PORT)"
proxy2="$(worker_var 2 E2E_PROXY_PORT)"
worker_exec 1 bash "$SCRIPTS/proxy-mode.sh" 502 >/dev/null
code1="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$proxy1/v1/ping" || true)"
code2="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$proxy2/v1/ping" || true)"
[[ "$code1" == "502" ]] || fail "proxy do w1 em modo 502 deveria devolver 502 (veio $code1)"
[[ "$code2" != "502" && "$code2" != "000" ]] || fail "w2 foi afetado pelo 502 do w1 (veio $code2)"
verify_api_healthy "$(worker_var 2 E2E_API_PORT)" || fail "API do w2 caiu com o 502 do w1"
worker_exec 1 bash "$SCRIPTS/proxy-mode.sh" pass >/dev/null
code1="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "http://127.0.0.1:$proxy1/v1/ping" || true)"
[[ "$code1" != "502" ]] || fail "proxy do w1 continuou em 502 após voltar para pass"
ok "proxy-mode 502 isolado no w1; w2 segue saudável"

echo
echo "== 4. waha-group.sh up/down no w1 não mexe na API do w2 =="
w2_pid_before="$(cat "$RUNS_ROOT/workers/w2/api.pid")"
worker_exec 1 bash "$SCRIPTS/waha-group.sh" up >"$TMP/waha-up.log" 2>&1 || {
  cat "$TMP/waha-up.log" >&2
  fail "waha-group.sh up no w1 falhou"
}
w1_waha="$(worker_var 1 E2E_WAHA_PORT)"
curl -fsS --max-time 3 "http://127.0.0.1:$w1_waha/_mock/health" >/dev/null || fail "Fake WAHA do w1 não subiu"
verify_api_healthy "$(worker_var 1 E2E_API_PORT)" || fail "API do w1 não ficou saudável com WAHA"
[[ "$(cat "$RUNS_ROOT/workers/w1/api.whatsapp" 2>/dev/null || true)" == "waha http://127.0.0.1:$w1_waha" ]] ||
  fail "w1: marcador api.whatsapp não aponta para o Fake WAHA do worker"
worker_exec 1 bash "$SCRIPTS/waha-group.sh" down >"$TMP/waha-down.log" 2>&1 || {
  cat "$TMP/waha-down.log" >&2
  fail "waha-group.sh down no w1 falhou"
}
[[ "$(cat "$RUNS_ROOT/workers/w2/api.pid")" == "$w2_pid_before" ]] ||
  fail "down do WAHA no w1 trocou o PID da API do w2"
kill -0 "$w2_pid_before" 2>/dev/null || fail "API do w2 morreu após waha-group down no w1"
verify_api_healthy "$(worker_var 2 E2E_API_PORT)" || fail "API do w2 não está saudável após waha-group down no w1"
verify_api_healthy "$(worker_var 1 E2E_API_PORT)" || fail "API do w1 não voltou saudável após waha-group down"
if curl -fsS --max-time 2 "http://127.0.0.1:$w1_waha/_mock/health" >/dev/null 2>&1; then
  fail "Fake WAHA do w1 continuou no ar após waha-group down"
fi
ok "waha-group up/down no w1 preservou PID e saúde da API do w2"

echo
echo "== 5. down 1 mantém w2 com dados e remove banco/bucket do w1 =="
special_path="pasta/objeto%20teste%2B1%26x.txt"
code="$(s3_status PUT "/e2e-photos-patrol-w1/$special_path" --data-binary "conteudo-w1")"
[[ "$code" == "200" || "$code" == "201" ]] || fail "não gravei objeto no bucket do w1 (HTTP $code)"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1/$special_path")" == "200" ]] || fail "objeto do w1 não aparece"
worker_exec 1 bash "$SCRIPTS/sql.sh" "INSERT INTO types (type) VALUES ('W1_DROP_$$');" >/dev/null
w1_pid_before="$(cat "$RUNS_ROOT/workers/w1/api.pid")"
w1_proxy_pid_before="$(cat "$RUNS_ROOT/workers/w1/proxy.pid")"
w1_proxy_port="$(worker_var 1 E2E_PROXY_PORT)"
w2_pid_before2="$(cat "$RUNS_ROOT/workers/w2/api.pid")"
worker_down 1 || fail "down 1 falhou"
kill -0 "$w1_pid_before" 2>/dev/null && fail "API do w1 continuou viva após down"
kill -0 "$w1_proxy_pid_before" 2>/dev/null && fail "proxy do w1 continuou vivo após down"
port_listening "$w1_proxy_port" && fail "porta do proxy do w1 continuou escutando após down"
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w1'")" != "1" ]] ||
  fail "banco workshop_db_w1 não sumiu no down 1"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1")" != "200" ]] || fail "bucket e2e-photos-patrol-w1 não sumiu no down 1"
[[ ! -e "$RUNS_ROOT/workers/w1/worker.env" ]] || fail "worker.env do w1 sobrou após down"
[[ ! -e "$RUNS_ROOT/workers/w1/api.pid" && ! -e "$RUNS_ROOT/workers/w1/proxy.pid" ]] ||
  fail "PID files do w1 sobraram após down"
[[ ! -e "$RUNS_ROOT/workers/w1/api.source" && ! -e "$RUNS_ROOT/workers/w1/api.whatsapp" &&
  ! -e "$RUNS_ROOT/workers/w1/proxy.mode" ]] || fail "marcadores do w1 sobraram após down"
[[ -s "$RUNS_ROOT/workers/w1/api.log" ]] || fail "log da API do w1 não ficou legível após down"
[[ "$(cat "$RUNS_ROOT/workers/w2/api.pid")" == "$w2_pid_before2" ]] || fail "PID da API do w2 mudou no down 1"
kill -0 "$w2_pid_before2" 2>/dev/null || fail "API do w2 morreu no down 1"
verify_api_healthy "$(worker_var 2 E2E_API_PORT)" || fail "API do w2 não saudável após down 1"
[[ "$(worker_psql 2 "SELECT count(*) FROM types WHERE type = '$marker2'")" == "1" ]] ||
  fail "dados do w2 sumiram no down 1"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w2")" == "200" ]] || fail "bucket do w2 sumiu no down 1"
ok "down 1 removeu banco/bucket/processos/estado do w1 e preservou w2 + logs"

echo
echo "== 6. down 1 duas vezes é idempotente =="
worker_down 1 || fail "primeiro down 1 (repetido) falhou"
worker_down 1 || fail "segundo down 1 falhou"
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w1'")" != "1" ]] ||
  fail "down repetido deixou banco do w1"
ok "down 1 repetido retorna 0 sem deixar recursos"

echo
echo "== 7. kill -9 em API/proxy: down limpa e up por cima dos restos funciona =="
worker_up 1 >"$TMP/up7a.log" 2>&1 || { cat "$TMP/up7a.log" >&2; fail "up 1 (cenário 7) falhou"; }
old_api="$(cat "$RUNS_ROOT/workers/w1/api.pid")"
old_proxy="$(cat "$RUNS_ROOT/workers/w1/proxy.pid")"
kill -9 "$old_api" "$old_proxy" 2>/dev/null || true
for _ in $(seq 1 50); do
  kill -0 "$old_api" 2>/dev/null || kill -0 "$old_proxy" 2>/dev/null || break
  sleep 0.1
done
worker_down 1 || fail "down 1 após kill -9 falhou"
kill -0 "$old_api" 2>/dev/null && fail "API morta por kill -9 ainda aparece viva"
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w1'")" != "1" ]] ||
  fail "down após kill -9 deixou banco do w1"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1")" != "200" ]] || fail "down após kill -9 deixou bucket do w1"
worker_up 1 >"$TMP/up7b.log" 2>&1 || { cat "$TMP/up7b.log" >&2; fail "up 1 (segundo do cenário 7) falhou"; }
killed_api="$(cat "$RUNS_ROOT/workers/w1/api.pid")"
killed_proxy="$(cat "$RUNS_ROOT/workers/w1/proxy.pid")"
kill -9 "$killed_api" "$killed_proxy" 2>/dev/null || true
sleep 0.3
worker_up 1 >"$TMP/up7c.log" 2>&1 || { cat "$TMP/up7c.log" >&2; fail "up 1 direto por cima dos restos falhou"; }
verify_api_healthy "$(worker_var 1 E2E_API_PORT)" || fail "API do w1 não saudável após up por cima"
port_listening "$(worker_var 1 E2E_PROXY_PORT)" || fail "proxy do w1 não subiu após up por cima"
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w1'")" == "1" ]] ||
  fail "up por cima não recriou banco do w1"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1")" == "200" ]] || fail "up por cima não recriou bucket do w1"
ok "down limpa restos de kill -9 e up direto por cima dos restos funciona"

echo
echo "== 8. .pid apontando para processo alheio vivo não mata o alheio =="
api_real="$(cat "$RUNS_ROOT/workers/w1/api.pid")"
proxy_real="$(cat "$RUNS_ROOT/workers/w1/proxy.pid")"
sleep 60 &
sleep_pid=$!
AUX_PIDS+=("$sleep_pid")
env E2E_RUNS_DIR="$RUNS_ROOT/workers/w1" tail -f "$SCRIPTS/proxy.py" >/dev/null 2>&1 &
tail_pid=$!
AUX_PIDS+=("$tail_pid")
env E2E_RUNS_DIR="$RUNS_ROOT/workers/w1" bash -c 'sleep 60' gradle >/dev/null 2>&1 &
gradle_pid=$!
AUX_PIDS+=("$gradle_pid")
sleep 0.2
printf '%s\n' "$sleep_pid" >"$RUNS_ROOT/workers/w1/api.pid"
rm -f "$RUNS_ROOT/workers/w1/proxy.pid"
worker_down 1 || fail "down 1 com .pid alheio falhou"
kill -0 "$sleep_pid" 2>/dev/null || fail "down matou o processo alheio do .pid (sleep)"
kill -0 "$tail_pid" 2>/dev/null || fail "down matou tail -f proxy.py com o ambiente do worker"
kill -0 "$gradle_pid" 2>/dev/null || fail "down matou bash -c com 'gradle' no argv e ambiente do worker"
kill -0 "$api_real" 2>/dev/null && fail "down não encerrou a API real do worker com .pid trocado"
kill -0 "$proxy_real" 2>/dev/null && fail "down não encerrou o proxy órfão sem .pid"
for p in "$sleep_pid" "$tail_pid" "$gradle_pid"; do
  kill "$p" 2>/dev/null || true
  wait "$p" 2>/dev/null || true
  untrack_aux "$p"
done
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w1'")" != "1" ]] ||
  fail "down com .pid alheio não removeu banco do w1"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1")" != "200" ]] || fail "down com .pid alheio não removeu bucket do w1"
ok ".pid de processo alheio é ignorado sem matar o alheio; API/proxy reais e órfão são limpos"

echo
echo "== 9. banco com dono de outro diretório =="
foreign_owner="$TMP/outro-checkout/workshop-e2e-stack/.runs/workers/w3"
foreign_db="workshop_db_w3"
foreign_bucket="e2e-photos-patrol-w3"
worker_down 3 >/dev/null 2>&1 || true
admin_psql -q -c "CREATE DATABASE \"$foreign_db\";" -c "COMMENT ON DATABASE \"$foreign_db\" IS '$foreign_owner';" >/dev/null
[[ "$(s3_status PUT "/$foreign_bucket")" =~ ^(200|201|409)$ ]] || fail "não criei bucket estrangeiro de teste"
[[ "$(s3_status PUT "/$foreign_bucket/foreign.txt" --data-binary "foreign")" =~ ^(200|201)$ ]] ||
  fail "não gravei objeto no bucket estrangeiro de teste"
up3_rc=0
up3_out="$(env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" up 3 2>&1)" || up3_rc=$?
(( up3_rc != 0 )) || fail "up 3 deveria falhar com banco de outro dono"
grep -qF "$foreign_owner" <<<"$up3_out" || fail "up 3 não disse quem é o dono do banco: $up3_out"
grep -q "worker.sh down 3" <<<"$up3_out" || fail "up 3 não ensinou o down a partir do checkout dono"
grep -qi "DROP DATABASE" <<<"$up3_out" || fail "up 3 não ensinou o DROP DATABASE manual"
[[ "$(admin_psql -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = '$foreign_db'")" == "$foreign_owner" ]] ||
  fail "up 3 alterou o dono/banco alheio"
[[ "$(s3_status HEAD "/$foreign_bucket/foreign.txt")" == "200" ]] || fail "up 3 mexeu no bucket alheio"
[[ ! -e "$RUNS_ROOT/workers/w3/worker.env" ]] || fail "up 3 deixou worker.env apesar do banco alheio"
worker_down 3 || fail "down 3 com banco de outro dono deveria sair 0"
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = '$foreign_db'")" == "1" ]] ||
  fail "down 3 removeu banco de outro dono"
[[ "$(admin_psql -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = '$foreign_db'")" == "$foreign_owner" ]] ||
  fail "down 3 mudou o dono do banco alheio"
[[ "$(s3_status HEAD "/$foreign_bucket/foreign.txt")" == "200" ]] || fail "down 3 mexeu no bucket alheio"
admin_psql -q -c "DROP DATABASE \"$foreign_db\" WITH (FORCE);" >/dev/null
direct_bucket_remove "$foreign_bucket" || fail "não limpei o bucket estrangeiro de teste"
ok "dono estrangeiro: up 3 falha indicando dono/limpeza, down 3 sai 0 e preserva banco/bucket"

echo
echo "== 10. stack normal continua saudável e com dados após down de todos os workers =="
worker_down 1 >/dev/null 2>&1 || true
worker_down 2 >/dev/null 2>&1 || true
worker_down 3 >/dev/null 2>&1 || true
[[ "$(cat "$NORMAL_RUNS/api.pid")" == "$NORMAL_API_PID" ]] || fail "stack normal trocou o PID da API"
kill -0 "$NORMAL_API_PID" 2>/dev/null || fail "API da stack normal morreu"
verify_api_healthy "$NORMAL_API_PORT" || fail "API da stack normal não está saudável"
port_listening "$NORMAL_PROXY_PORT" || fail "proxy da stack normal caiu"
[[ "$(PGPASSWORD="$DB_PASS" psql -h "$DB_HOST" -p "$DB_PORT" -U "$DB_USER" -d workshop_db -tAc "SELECT count(*) FROM \"$NORMAL_TABLE\" WHERE token = '$NORMAL_TOKEN'")" == "1" ]] ||
  fail "dados da stack normal se perderam após down dos workers"
[[ "$(s3_status HEAD "/e2e-photos-w1/$NORMAL_KEY")" == "200" ]] || fail "objeto da stack normal sumiu após down dos workers"
for k in 1 2 3; do
  [[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w$k'")" != "1" ]] ||
    fail "banco de worker w$k sobrou após down de todos"
  [[ "$(s3_status HEAD "/e2e-photos-patrol-w$k")" != "200" ]] || fail "bucket de worker w$k sobrou após down de todos"
done
ok "stack normal (workshop_db + e2e-photos-w1) preservou PID, saúde, banco e objeto"

echo
echo "== 11. SIGINT no meio do up não deixa processo, banco nem bucket =="
worker_down 1 >/dev/null 2>&1 || true
sig_file="$TMP/sigint.pid"
env --default-signal=INT setsid bash -c 'echo $$ > "$1"; exec bash "$2" up 1' _ "$sig_file" "$SCRIPTS/worker.sh" \
  >"$TMP/sigint.log" 2>&1 &
sig_launcher=$!
for _ in $(seq 1 200); do
  [[ -s "$sig_file" ]] && break
  sleep 0.05
done
[[ -s "$sig_file" ]] || { cat "$TMP/sigint.log" >&2; fail "não consegui iniciar o up para o SIGINT"; }
sig_pid="$(cat "$sig_file")"
for _ in $(seq 1 400); do
  if [[ -f "$RUNS_ROOT/workers/w1/api.pid" ]]; then
    break
  fi
  kill -0 "$sig_pid" 2>/dev/null || break
  sleep 0.05
done
if ! kill -0 "$sig_pid" 2>/dev/null; then
  cat "$TMP/sigint.log" >&2
  fail "up terminou antes de receber o SIGINT"
fi
kill -INT -- "-$sig_pid" 2>/dev/null || kill -INT "$sig_pid" 2>/dev/null || true
sig_rc=0
wait "$sig_launcher" 2>/dev/null || sig_rc=$?
for _ in $(seq 1 200); do
  kill -0 "$sig_pid" 2>/dev/null || break
  sleep 0.05
done
kill -0 "$sig_pid" 2>/dev/null && fail "processo do up sobreviveu ao SIGINT"
(( sig_rc != 0 )) || fail "up interrompido por SIGINT saiu 0"
[[ "$(worker_proc_count 1)" == "0" ]] || fail "SIGINT deixou processo do worker w1 vivo"
[[ "$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = 'workshop_db_w1'")" != "1" ]] ||
  fail "SIGINT deixou banco workshop_db_w1"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1")" != "200" ]] || fail "SIGINT deixou bucket e2e-photos-patrol-w1"
[[ ! -e "$RUNS_ROOT/workers/w1/worker.env" ]] || fail "SIGINT deixou worker.env"
ok "SIGINT no meio do up desfez processo, banco, bucket e estado (rc=$sig_rc)"

echo
echo "== 12. k inválido retorna 2 =="
for cmd in up down; do
  for k in 0 4 x ""; do
    rc=0
    out="$(env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" "$cmd" "$k" 2>&1)" || rc=$?
    [[ "$rc" == "2" ]] || fail "worker.sh $cmd '$k' deveria retornar 2 (retornou $rc)"
    [[ -n "$out" ]] || fail "worker.sh $cmd '$k' não mostrou mensagem"
  done
done
rc=0
out="$(env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" up 2>&1)" || rc=$?
[[ "$rc" == "2" ]] || fail "worker.sh up sem k deveria retornar 2 (retornou $rc)"
ok "k inválido (0, 4, x, vazio e ausente) retorna 2 com mensagem"

echo
echo "== 13. segundo sinal durante o rollback (INT+INT e INT+TERM) =="
for mode in int_int int_term; do
  worker_down 1 >/dev/null 2>&1 || true
  start_bg_up 1 "$TMP/sig-$mode.log" "$TMP/sig-$mode.pid"
  for i in $(seq 1 300); do
    s3_status PUT "/e2e-photos-patrol-w1/sig-$mode-$i" --data-binary x >/dev/null
  done
  kill -INT -- "-$BG_RUNNER_PID" 2>/dev/null || true
  sleep 0.6
  if [[ "$mode" == int_int ]]; then
    kill -INT -- "-$BG_RUNNER_PID" 2>/dev/null || true
  else
    kill -TERM -- "-$BG_RUNNER_PID" 2>/dev/null || true
  fi
  sig_rc=0
  finish_bg_runner || sig_rc=$?
  (( sig_rc != 0 )) || fail "up com segundo sinal ($mode) deveria sair diferente de 0"
  assert_worker_clean 1
  ok "segundo sinal ($mode) durante o rollback não deixa sobras"
done

echo
echo "== 14. up | tee interrompido por SIGINT =="
worker_down 1 >/dev/null 2>&1 || true
TEE_RUNNER="$TMP/run_up_tee.sh"
cat >"$TEE_RUNNER" <<'EOF'
#!/usr/bin/env bash
bash "$1" up "$2" 2>&1 | tee "$3"
EOF
chmod +x "$TEE_RUNNER"
env --default-signal=INT,TERM setsid bash "$TEE_RUNNER" "$SCRIPTS/worker.sh" 1 "$TMP/tee-up.log" \
  >/dev/null 2>&1 &
tee_runner=$!
AUX_PIDS+=("$tee_runner")
wait_path "$RUNS_ROOT/workers/w1/api.pid" 1200 || fail "up | tee não chegou a iniciar a API"
kill -INT -- "-$tee_runner" 2>/dev/null || true
for _ in $(seq 1 200); do
  [[ ! -e "$RUNS_ROOT/workers/w1/worker.env" ]] && break
  sleep 0.05
done
sleep 0.3
kill -KILL -- "-$tee_runner" 2>/dev/null || kill -KILL "$tee_runner" 2>/dev/null || true
wait "$tee_runner" 2>/dev/null || true
untrack_aux "$tee_runner"
assert_worker_clean 1
ok "up | tee interrompido desfaz tudo sem abortar no SIGPIPE"

echo
echo "== 15. up & em script sem job control com INT no grupo =="
worker_down 1 >/dev/null 2>&1 || true
start_bg_up 1 "$TMP/bg-up.log" "$TMP/bg-up.pid"
kill -INT -- "-$BG_RUNNER_PID" 2>/dev/null || true
bg_rc=0
finish_bg_runner || bg_rc=$?
(( bg_rc != 0 )) || fail "up & deveria ser interrompido pelo INT no grupo (rc=0)"
assert_worker_clean 1
ok "up & em script sem job control recebe INT no grupo e desfaz tudo"

echo
echo "== 16. TERM no meio do up =="
worker_down 1 >/dev/null 2>&1 || true
start_bg_up 1 "$TMP/term-up.log" "$TMP/term-up.pid"
kill -TERM -- "-$BG_RUNNER_PID" 2>/dev/null || true
term_rc=0
finish_bg_runner || term_rc=$?
(( term_rc != 0 )) || fail "up interrompido por TERM deveria sair diferente de 0"
assert_worker_clean 1
ok "TERM no meio do up desfaz processo, banco, bucket e estado"

echo
echo "== 17. falha do api-start.sh desfaz o up =="
worker_down 1 >/dev/null 2>&1 || true
FAIL_API="$TMP/api-fail"
mkdir -p "$FAIL_API"
git -C "$FAIL_API" init -q
printf '#!/bin/sh\necho falha >&2\nexit 1\n' >"$FAIL_API/gradlew"
chmod +x "$FAIL_API/gradlew"
git -C "$FAIL_API" add gradlew
git -C "$FAIL_API" -c user.email=e2e@test -c user.name=e2e commit -qm fail
fail_rc=0
env API_DIR="$FAIL_API" E2E_API_JAR_CACHE_DIR="$TMP/jar-fail" bash "$SCRIPTS/worker.sh" up 1 \
  >"$TMP/api-fail.log" 2>&1 || fail_rc=$?
(( fail_rc != 0 )) || fail "up com api-start.sh falhando deveria sair diferente de 0"
assert_worker_clean 1
ok "falha do api-start.sh desfaz banco, bucket e worker.env"

echo
echo "== 18. chamador com E2E_RUNS_DIR do worker não é morto =="
worker_down 1 >/dev/null 2>&1 || true
worker_up 1 >"$TMP/up-caller.log" 2>&1 || { cat "$TMP/up-caller.log" >&2; fail "up 1 (chamador) falhou"; }
caller_alive="$TMP/caller-alive"
caller_rc=0
env E2E_RUNS_DIR="$RUNS_ROOT/workers/w1" python3 -c '
import subprocess, sys
rc = subprocess.call(["bash", sys.argv[2], "down", "1"])
open(sys.argv[3], "w").write("vivo\n")
sys.exit(rc)
' "$SCRIPTS/proxy.py" "$SCRIPTS/worker.sh" "$caller_alive" || caller_rc=$?
(( caller_rc == 0 )) || fail "down chamado por processo chamador falhou (rc=$caller_rc)"
[[ -f "$caller_alive" ]] || fail "down matou o processo chamador com o E2E_RUNS_DIR do worker"
assert_worker_clean 1
ok "processo chamador com E2E_RUNS_DIR do worker não é morto"

echo
echo "== 19. banco sem dono não trava o up =="
worker_down 3 >/dev/null 2>&1 || true
admin_psql -q -c 'DROP DATABASE IF EXISTS "workshop_db_w3" WITH (FORCE);' >/dev/null 2>&1 || true
admin_psql -q -c 'CREATE DATABASE "workshop_db_w3";' >/dev/null
timeout_rc=0
timeout 90 env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" up 3 >"$TMP/up-ownerless.log" 2>&1 || timeout_rc=$?
if (( timeout_rc != 0 )); then
  cat "$TMP/up-ownerless.log" >&2
  fail "up com banco sem dono falhou ou estourou timeout (rc=$timeout_rc)"
fi
owner="$(admin_psql -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = 'workshop_db_w3'")"
[[ "$owner" == "$TEST_ROOT/.runs/workers/w3" ]] || fail "banco sem dono não foi assumido pelo worker (dono='$owner')"
verify_api_healthy "$(worker_var 3 E2E_API_PORT)" || fail "API do w3 não ficou saudável após assumir banco sem dono"
worker_down 3 || fail "down 3 após banco sem dono falhou"
assert_worker_clean 3
ok "banco sem dono não trava o up e termina com dono correto"

echo
echo "== 20. containers fora do ar (portas mortas) =="
dead_rc=0
dead_out="$(env API_DIR="$API_DIR" E2E_DB_PORT=1 E2E_S3_PORT=1 bash "$SCRIPTS/worker.sh" up 1 2>&1)" || dead_rc=$?
(( dead_rc != 0 )) || fail "up com portas mortas deveria sair diferente de 0"
grep -q 'scripts/db-up.sh' <<<"$dead_out" || fail "up sem containers não orientou rodar db-up.sh: $dead_out"
dead_down_rc=0
env API_DIR="$API_DIR" E2E_DB_PORT=1 E2E_S3_PORT=1 bash "$SCRIPTS/worker.sh" down 1 \
  >/dev/null 2>&1 || dead_down_rc=$?
[[ "$dead_down_rc" == "0" ]] || fail "down com containers fora deveria sair 0 (rc=$dead_down_rc)"
ok "containers fora: up falha com instrução de db-up.sh e down sai 0"

echo
echo "== 21. down por symlink =="
worker_down 1 >/dev/null 2>&1 || true
worker_up 1 >"$TMP/up-symlink.log" 2>&1 || { cat "$TMP/up-symlink.log" >&2; fail "up 1 (symlink) falhou"; }
ln -sfn "$TEST_ROOT" "$TMP/e2e-link"
worker_exec 1 bash "$TMP/e2e-link/scripts/waha-group.sh" up >"$TMP/waha-symlink.log" 2>&1 || {
  cat "$TMP/waha-symlink.log" >&2
  fail "waha-group up por symlink falhou"
}
env API_DIR="$API_DIR" bash "$TMP/e2e-link/scripts/worker.sh" down 1 \
  >"$TMP/down-symlink.log" 2>&1 || { cat "$TMP/down-symlink.log" >&2; fail "down por symlink falhou"; }
assert_worker_clean 1
ok "up pelo caminho real e down por symlink usam o mesmo worker"

echo
echo "== 22. bucket órfão preservado e falha ao remover bucket mantém o banco =="
worker_down 3 >/dev/null 2>&1 || true
admin_psql -q -c 'DROP DATABASE IF EXISTS "workshop_db_w3" WITH (FORCE);' >/dev/null 2>&1 || true
direct_bucket_remove e2e-photos-patrol-w3 >/dev/null 2>&1 || true
[[ "$(s3_status PUT "/e2e-photos-patrol-w3")" =~ ^(200|201)$ ]] || fail "não criei bucket órfão de teste"
[[ "$(s3_status PUT "/e2e-photos-patrol-w3/orphan.txt" --data-binary x)" =~ ^(200|201)$ ]] ||
  fail "não gravei objeto no bucket órfão de teste"
worker_down 3 >/dev/null 2>&1 || fail "down 3 com bucket órfão sem banco deveria sair 0"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w3")" == "200" ]] || fail "down 3 apagou bucket órfão sem banco"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w3/orphan.txt")" == "200" ]] || fail "down 3 apagou objeto do bucket órfão sem banco"
direct_bucket_remove e2e-photos-patrol-w3 || fail "não limpei bucket órfão de teste"
ok "bucket órfão sem banco é preservado pelo down"

worker_down 1 >/dev/null 2>&1 || true
worker_up 1 >"$TMP/up-bucket-fail.log" 2>&1 || { cat "$TMP/up-bucket-fail.log" >&2; fail "up 1 (falha bucket) falhou"; }
cp "$(worker_env_file 1)" "$TMP/worker.env.bak"
python3 - "$(worker_env_file 1)" <<'PY'
import re
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    text = f.read()
text = re.sub(r"^export E2E_S3_SECRET_KEY=.*$", "export E2E_S3_SECRET_KEY=wrong-secret", text, flags=re.M)
with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY
bucket_fail_rc=0
worker_down 1 >"$TMP/down-bucket-fail.log" 2>&1 || bucket_fail_rc=$?
(( bucket_fail_rc != 0 )) || fail "down com falha ao remover bucket deveria sair diferente de 0"
[[ "$(admin_psql -tAc "SELECT COALESCE(shobj_description(oid, 'pg_database'), '') FROM pg_database WHERE datname = 'workshop_db_w1'")" == "$TEST_ROOT/.runs/workers/w1" ]] ||
  fail "down dropou banco após falha na remoção do bucket"
[[ "$(s3_status HEAD "/e2e-photos-patrol-w1")" == "200" ]] || fail "bucket do w1 deveria continuar após falha"
cp "$TMP/worker.env.bak" "$(worker_env_file 1)"
worker_down 1 >/dev/null 2>&1 || fail "down repetido após restaurar credencial falhou"
assert_worker_clean 1
ok "falha ao remover bucket mantém o banco e o down pode ser repetido"

echo
echo "== 23. .env sintético com WHATSAPP_* não vaza para o worker =="
worker_down 1 >/dev/null 2>&1 || true
cat >"$TEST_ROOT/.env" <<'EOF'
E2E_DB_HOST=127.0.0.1
E2E_DB_PORT=5545
E2E_DB_NAME=workshop_db
E2E_DB_USER=workshop_admin
E2E_DB_PASSWORD=pass
E2E_S3_HOST=127.0.0.1
E2E_S3_PORT=7070
E2E_S3_REGION=us-east-1
E2E_S3_ACCESS_KEY=e2e-photos-test-access
E2E_S3_SECRET_KEY=e2e-photos-test-secret-0123456789
E2E_PHOTOS_STORAGE=1
E2E_ADMIN_API_KEY=worker-env-synthetic-admin
WHATSAPP_NOTIFICATIONS_ENABLED=true
WHATSAPP_PROVIDER=waha
WHATSAPP_DEV_ALLOWLIST=5511999999999
WAHA_BASE_URL=http://127.0.0.1:3010
WAHA_SESSION=default
WAHA_API_KEY=leak
EOF
env API_DIR="$API_DIR" bash "$SCRIPTS/worker.sh" up 1 >"$TMP/up-envfile.log" 2>&1 || {
  rm -f "$TEST_ROOT/.env"
  cat "$TMP/up-envfile.log" >&2
  fail "up 1 com .env sintético falhou"
}
grep -qx 'WHATSAPP_PROVIDER=noop' <<<"$(api_process_env 1)" || fail ".env sintético fez API subir com provider waha"
grep -qx 'WHATSAPP_NOTIFICATIONS_ENABLED=false' <<<"$(api_process_env 1)" || fail ".env sintético ativou notificações WhatsApp"
worker_exec 1 bash "$SCRIPTS/waha-group.sh" up >"$TMP/waha-envfile-up.log" 2>&1 || {
  cat "$TMP/waha-envfile-up.log" >&2
  fail "waha-group up falhou com .env sintético"
}
grep -qx 'WHATSAPP_PROVIDER=waha' <<<"$(api_process_env 1)" || fail "waha-group up não ligou provider waha"
grep -qx 'WHATSAPP_NOTIFICATIONS_ENABLED=true' <<<"$(api_process_env 1)" || fail "waha-group up não ligou notificações"
worker_exec 1 bash "$SCRIPTS/waha-group.sh" down >"$TMP/waha-envfile-down.log" 2>&1 || {
  cat "$TMP/waha-envfile-down.log" >&2
  fail "waha-group down falhou com .env sintético"
}
grep -qx 'WHATSAPP_PROVIDER=noop' <<<"$(api_process_env 1)" || fail "waha-group down não voltou provider noop"
grep -qx 'WHATSAPP_NOTIFICATIONS_ENABLED=false' <<<"$(api_process_env 1)" || fail "waha-group down não desligou notificações"
verify_api_healthy "$(worker_var 1 E2E_API_PORT)" || fail "API do w1 não ficou saudável com .env sintético"
worker_down 1 || fail "down 1 após .env sintético falhou"
rm -f "$TEST_ROOT/.env"
assert_worker_clean 1
ok ".env com WHATSAPP_* não vaza; waha-group up liga e down desliga"

echo
echo "== 24. sinais durante o down, HUP e leitor do pipe encerrado no up =="
worker_up 1 >"$TMP/up24.log" 2>&1 || { cat "$TMP/up24.log" >&2; fail "up 1 (cenário 24) falhou"; }
env --default-signal=INT,TERM,HUP API_DIR="$API_DIR" setsid bash "$SCRIPTS/worker.sh" down 1 \
  >"$TMP/down24.log" 2>&1 &
down_pid=$!
for sig in INT TERM HUP INT; do
  sleep 0.15
  kill "-$sig" -- "-$down_pid" 2>/dev/null || true
done
down_rc=0
wait "$down_pid" || down_rc=$?
[[ "$down_rc" == "0" ]] || { cat "$TMP/down24.log" >&2; fail "down interrompido por sinais saiu com $down_rc"; }
assert_worker_clean 1

env --default-signal=HUP API_DIR="$API_DIR" setsid bash "$SCRIPTS/worker.sh" up 1 \
  >"$TMP/up24-hup.log" 2>&1 &
up_pid=$!
wait_path "$RUNS_ROOT/workers/w1/api.pid" 400 || fail "up 1 (HUP) não iniciou a API"
kill -HUP -- "-$up_pid" 2>/dev/null || fail "up 1 terminou antes do HUP"
up_rc=0
wait "$up_pid" || up_rc=$?
(( up_rc != 0 )) || fail "up 1 com HUP deveria sair diferente de 0"
assert_worker_clean 1

set +o pipefail
worker_up 1 2>"$TMP/up24-pipe.log" | true
set -o pipefail
for _ in $(seq 1 100); do
  [[ -e "$RUNS_ROOT/workers/w1/worker.env" ]] || break
  sleep 0.1
done
assert_worker_clean 1
ok "down resiste a INT/TERM/HUP; HUP e pipe fechado no up desfazem tudo"

echo
echo "OK: $CHECKS verificações do worker isolado passaram."
