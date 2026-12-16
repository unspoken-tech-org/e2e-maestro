#!/usr/bin/env bash
# Valida a integração do Fake WAHA com a stack E2E: start/stop idempotentes,
# health, sendText + /_mock/messages e detecção/encerramento pelo stack-procs.sh
# (PID file, porta e assinatura de processo órfão).
#
# Uso:
#   bash workshop-e2e-stack/scripts/tests/test-waha-stack.sh
#
# Roda numa cópia temporária de scripts/ + .runs/, em porta livre: não toca na
# stack real do desenvolvedor. Encerra tudo ao final (trap EXIT).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/waha-stack-test.XXXXXX")"
TEST_ROOT="$TMP/e2e"

mkdir -p "$TEST_ROOT"
cp -a "$REPO_ROOT/scripts" "$TEST_ROOT/scripts"
cp "$REPO_ROOT/.env.example" "$TEST_ROOT/.env.example"
rm -rf "$TEST_ROOT/scripts/__pycache__" "$TEST_ROOT/scripts/tests"

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

export E2E_RUNS_DIR="$TEST_ROOT/.runs"
E2E_WAHA_PORT="$(free_port)"
export E2E_WAHA_PORT
export E2E_WAHA_SESSION="oficina"
export E2E_WAHA_API_KEY="stack-test-key"
SCRIPTS="$TEST_ROOT/scripts"
WAHA_URL="http://127.0.0.1:$E2E_WAHA_PORT"
PID_FILE="$E2E_RUNS_DIR/waha.pid"
ORPHAN_PID=""
CHECKS=0

mkdir -p "$E2E_RUNS_DIR"

ok() {
  CHECKS=$((CHECKS + 1))
  printf '  ok   %s\n' "$1"
}

fail() {
  printf '  FAIL %s\n' "$1" >&2
  exit 1
}

cleanup() {
  bash "$SCRIPTS/waha-mock-stop.sh" >/dev/null 2>&1 || true
  if [[ -n "$ORPHAN_PID" ]]; then
    kill -TERM "-$ORPHAN_PID" 2>/dev/null || kill -TERM "$ORPHAN_PID" 2>/dev/null || true
    sleep 0.3
    kill -KILL "-$ORPHAN_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

healthy() { curl -fsS --max-time 1 "$WAHA_URL/_mock/health" >/dev/null 2>&1; }

wait_healthy() {
  local _
  for _ in $(seq 1 100); do
    healthy && return 0
    sleep 0.1
  done
  return 1
}

wait_down() {
  local _
  for _ in $(seq 1 100); do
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

echo "== Fake WAHA: scripts de start/stop =="
start_out="$(bash "$SCRIPTS/waha-mock-start.sh")"
printf '%s\n' "$start_out"
wait_healthy || fail "health nao respondeu apos waha-mock-start.sh"
ok "waha-mock-start.sh sobe e responde /_mock/health"
[[ -f "$PID_FILE" ]] || fail "waha.pid nao criado"
[[ -f "$E2E_RUNS_DIR/waha.env" ]] || fail "waha.env nao criado"
ok "waha.pid e waha.env gravados em E2E_RUNS_DIR"

second_out="$(bash "$SCRIPTS/waha-mock-start.sh")"
grep -q "já está rodando" <<<"$second_out" || fail "start nao foi idempotente: $second_out"
ok "waha-mock-start.sh e idempotente (nao duplica processo)"

code="$(curl -sS -o /dev/null -w '%{http_code}' \
  -H "X-Api-Key: $E2E_WAHA_API_KEY" "$WAHA_URL/api/sessions/$E2E_WAHA_SESSION")"
[[ "$code" == "404" ]] || fail "GET sessao sem create deveria ser 404 (veio $code)"
code="$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST -H "X-Api-Key: $E2E_WAHA_API_KEY" -H 'Content-Type: application/json' \
  -d "{\"name\":\"$E2E_WAHA_SESSION\",\"start\":true}" "$WAHA_URL/api/sessions")"
[[ "$code" == "201" ]] || fail "POST /api/sessions deveria ser 201 (veio $code)"
ok "sessao criada via POST /api/sessions"

code="$(curl -sS -o /dev/null -w '%{http_code}' \
  -X POST -H "X-Api-Key: $E2E_WAHA_API_KEY" -H 'Content-Type: application/json' \
  -d "{\"session\":\"$E2E_WAHA_SESSION\",\"chatId\":\"5511999999999@c.us\",\"text\":\"OS 123\"}" \
  "$WAHA_URL/api/sendText")"
[[ "$code" == "201" ]] || fail "sendText deveria ser 201 (veio $code)"
count="$(curl -sS "$WAHA_URL/_mock/messages" |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["count"])')"
[[ "$count" == "1" ]] || fail "/_mock/messages deveria ter 1 mensagem (tem $count)"
ok "sendText registra payload em /_mock/messages"

echo
echo "== stack-procs.sh: deteccao por PID file/porta =="
listing="$(bash "$SCRIPTS/stack-procs.sh" list)"
printf '%s\n' "$listing"
table_has waha "$E2E_WAHA_PORT" "vivo (pidfile)" "$listing" ||
  fail "stack-procs list nao detectou waha por PID file/porta"
ok "stack-procs.sh list detecta waha (PID file + porta $E2E_WAHA_PORT)"

bash "$SCRIPTS/stack-procs.sh" kill waha
[[ ! -f "$PID_FILE" ]] || fail "stack-procs kill waha nao removeu o PID file"
wait_down || fail "mock continua respondendo apos stack-procs kill waha"
ok "stack-procs.sh kill waha encerra o mock e libera a porta"

echo
echo "== stack-procs.sh: deteccao por assinatura (orfao sem PID file) =="
setsid env \
  E2E_RUNS_DIR="$E2E_RUNS_DIR" \
  E2E_WAHA_PORT="$E2E_WAHA_PORT" \
  E2E_WAHA_SESSION="$E2E_WAHA_SESSION" \
  E2E_WAHA_API_KEY="$E2E_WAHA_API_KEY" \
  python3 "$SCRIPTS/waha-mock.py" >"$E2E_RUNS_DIR/orphan.log" 2>&1 &
ORPHAN_PID=$!
wait_healthy || fail "mock orfao nao subiu (log: $E2E_RUNS_DIR/orphan.log)"
rm -f "$PID_FILE"

listing="$(bash "$SCRIPTS/stack-procs.sh" list)"
printf '%s\n' "$listing"
table_has waha "$E2E_WAHA_PORT" "órfão via" "$listing" ||
  fail "stack-procs list nao detectou o mock orfao por porta/assinatura"
ok "stack-procs.sh list detecta waha orfao (porta + assinatura do processo)"

bash "$SCRIPTS/stack-procs.sh" kill waha
wait_down || fail "mock orfao continua respondendo apos stack-procs kill waha"
if kill -0 "$ORPHAN_PID" 2>/dev/null; then
  fail "processo orfao $ORPHAN_PID ainda vivo apos kill"
fi
ORPHAN_PID=""
ok "stack-procs.sh kill waha encerra o orfao sem PID file"

echo
echo "== stop sem processo ativo =="
bash "$SCRIPTS/waha-mock-stop.sh" >/dev/null
ok "waha-mock-stop.sh e seguro sem mock ativo"

healthy && fail "porta $E2E_WAHA_PORT continua respondendo ao final"
ok "nenhum processo do Fake WAHA ficou rodando"

echo
echo "OK: $CHECKS verificacoes do Fake WAHA/stack passaram."
