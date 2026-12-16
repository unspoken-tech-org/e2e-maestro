#!/usr/bin/env bash
# Valida o teardown do WhatsApp automático (WORKS-69): o ramo
# `E2E_WAHA_SKIP_TEARDOWN_REBOOT=1` (pula o reboot de restauração da API, derruba o
# Fake WAHA e limpa o estado) e o ramo padrão (sem a variável ou `=0`: teardown
# completo, religando a API sem WAHA).
#
# Uso:
#   bash workshop-e2e-stack/scripts/tests/test-waha-teardown.sh
#
# Roda numa cópia temporária de scripts/ + .runs/, em portas livres, com `api-start.sh`,
# `api-stop.sh` e `waha-mock-stop.sh` SUBSTITUÍDOS por stubs que só registram a chamada:
# não toca na API, no banco nem no Fake WAHA reais. O health da API que o `down` consulta
# no ramo padrão vem de um servidor Python trivial local.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/waha-teardown-test.XXXXXX")"
TEST_ROOT="$TMP/e2e"
HEALTH_PID=""
CHECKS=0

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

export E2E_RUNS_DIR="$TEST_ROOT/.runs"
export E2E_API_PORT
E2E_API_PORT="$(free_port)"
export E2E_WAHA_PORT
E2E_WAHA_PORT="$(free_port)"
SCRIPTS="$TEST_ROOT/scripts"
export STUB_LOG="$TEST_ROOT/stub.log"

mkdir -p "$TEST_ROOT"
cp -a "$REPO_ROOT/scripts" "$TEST_ROOT/scripts"
cp "$REPO_ROOT/.env.example" "$TEST_ROOT/.env.example"
rm -rf "$SCRIPTS/__pycache__" "$SCRIPTS/tests"
mkdir -p "$E2E_RUNS_DIR"

# Stubs: registram a chamada e simulam os efeitos que o waha-group.sh confere depois.
stub() { # <nome> [linha extra de shell]
  cat >"$SCRIPTS/$1" <<EOF
#!/usr/bin/env bash
echo "$1" >>"\$STUB_LOG"
${2:-}
EOF
  chmod +x "$SCRIPTS/$1"
}
# A API "religada" sai sem WAHA: o marcador $E2E_RUNS_DIR/api.whatsapp some e o
# api.source continua com o MESMO SHA (é o que restart_api confere).
# shellcheck disable=SC2016 # avaliado pelo stub, não aqui
stub api-start.sh ': >"$E2E_RUNS_DIR/api.whatsapp"'
stub api-stop.sh
stub waha-mock-stop.sh

git -c user.email=e2e@test -c user.name=e2e -C "$TMP" init -q api
git -C "$TMP/api" commit -q --allow-empty -m "api"
API_DIR="$TMP/api"
SHA="$(git -C "$API_DIR" rev-parse HEAD)"

cleanup() {
  [[ -n "$HEALTH_PID" ]] && kill "$HEALTH_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

# Health da API que o `down` padrão consulta (curl -fsS .../actuator/health).
python3 - "$E2E_API_PORT" <<'PY' &
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"status":"UP"}')

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
HEALTH_PID=$!
for _ in $(seq 1 100); do
  curl -fsS --max-time 1 "http://127.0.0.1:$E2E_API_PORT/actuator/health" >/dev/null 2>&1 && break
  sleep 0.1
done

ok() {
  CHECKS=$((CHECKS + 1))
  printf '  ok   %s\n' "$1"
}
fail() {
  printf '  FAIL %s\n' "$1" >&2
  exit 1
}
calls() { [[ -f "$STUB_LOG" ]] && cat "$STUB_LOG" || true; }

# Estado de um `up` que religou a API com WAHA e subiu o Fake WAHA.
seed_state() {
  rm -f "$STUB_LOG"
  printf 'api_restarted\t%s\nwaha_started\n' "dir $API_DIR $API_DIR $SHA" >"$E2E_RUNS_DIR/waha-group.state"
  printf 'dir\n%s\n%s\n%s\n' "$API_DIR" "$API_DIR" "$SHA" >"$E2E_RUNS_DIR/api.source"
  printf 'waha http://127.0.0.1:%s\n' "$E2E_WAHA_PORT" >"$E2E_RUNS_DIR/api.whatsapp"
}

echo "== down com E2E_WAHA_SKIP_TEARDOWN_REBOOT=1 (pula reboot) =="
seed_state
out="$(E2E_WAHA_SKIP_TEARDOWN_REBOOT=1 bash "$SCRIPTS/waha-group.sh" down 2>&1)" || fail "down (skip) falhou: $out"
grep -q "pulando o reboot de restauração da API" <<<"$out" ||
  fail "down (skip) nao avisou que pulou o reboot: $out"
ok "down (skip) registra que pulou o reboot de restauração"
grep -qx "waha-mock-stop.sh" <<<"$(calls)" || fail "down (skip) nao derrubou o Fake WAHA: $(calls)"
ok "down (skip) derruba o Fake WAHA normalmente"
grep -qx "api-stop.sh" <<<"$(calls)" && fail "down (skip) chamou api-stop.sh (reboot nao foi pulado)"
grep -qx "api-start.sh" <<<"$(calls)" && fail "down (skip) religou a API (api-start.sh) — era para pular"
ok "down (skip) NAO religa a API (zero api-stop.sh/api-start.sh)"
[[ ! -e "$E2E_RUNS_DIR/waha-group.state" ]] || fail "down (skip) deixou estado pendente em waha-group.state"
ok "down (skip) limpa o estado do waha-group"
grep -qx "waha http://127.0.0.1:$E2E_WAHA_PORT" "$E2E_RUNS_DIR/api.whatsapp" ||
  fail "down (skip) mentiu sobre a API: o marcador api.whatsapp deveria continuar 'waha'"
ok "down (skip) mantem o marcador api.whatsapp coerente (API segue com WAHA)"

echo
echo "== down com E2E_WAHA_SKIP_TEARDOWN_REBOOT=0 (teardown completo) =="
seed_state
out="$(E2E_WAHA_SKIP_TEARDOWN_REBOOT=0 bash "$SCRIPTS/waha-group.sh" down 2>&1)" || fail "down (=0) falhou: $out"
grep -q "pulando o reboot" <<<"$out" && fail "down (=0) pulou o reboot: $out"
grep -qx "api-stop.sh" <<<"$(calls)" || fail "down (=0) nao parou a API antes de religar: $(calls)"
grep -qx "api-start.sh" <<<"$(calls)" || fail "down (=0) nao religou a API: $(calls)"
ok "down (=0) faz o teardown completo (api-stop.sh + api-start.sh)"
grep -qx "waha-mock-stop.sh" <<<"$(calls)" || fail "down (=0) nao derrubou o Fake WAHA: $(calls)"
ok "down (=0) derruba o Fake WAHA"
[[ ! -e "$E2E_RUNS_DIR/waha-group.state" ]] || fail "down (=0) deixou estado pendente em waha-group.state"
ok "down (=0) limpa o estado do waha-group"
[[ ! -s "$E2E_RUNS_DIR/api.whatsapp" ]] || fail "down (=0) nao restaurou o marcador noop (api-start.sh stub)"
ok "down (=0) devolve a API ao modo noop"

echo
echo "== down sem a variavel (padrao: teardown completo) =="
seed_state
out="$(bash "$SCRIPTS/waha-group.sh" down 2>&1)" || fail "down (padrao) falhou: $out"
grep -q "pulando o reboot" <<<"$out" && fail "down (padrao) pulou o reboot: $out"
grep -qx "api-start.sh" <<<"$(calls)" || fail "down (padrao) nao religou a API: $(calls)"
ok "down sem E2E_WAHA_SKIP_TEARDOWN_REBOOT se comporta como =0 (reboot completo)"

echo
echo "== down (skip) sem poderes: nada a desfazer =="
rm -f "$E2E_RUNS_DIR/waha-group.state" "$STUB_LOG"
out="$(E2E_WAHA_SKIP_TEARDOWN_REBOOT=1 bash "$SCRIPTS/waha-group.sh" down 2>&1)" || fail "down sem estado falhou: $out"
grep -q "nada a desfazer" <<<"$out" || fail "down sem estado nao avisou 'nada a desfazer': $out"
[[ -z "$(calls)" ]] || fail "down sem estado chamou stubs: $(calls)"
ok "down (skip) sem estado nao chama nada"

if [[ ! -f "$SCRIPTS/waha-mock-stop.sh" ]]; then
  fail "stub waha-mock-stop.sh sumiu"
fi

echo
echo "OK: $CHECKS verificacoes do teardown do WAHA (WORKS-69) passaram."
