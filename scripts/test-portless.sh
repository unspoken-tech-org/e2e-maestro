#!/usr/bin/env bash
# shellcheck disable=SC2016 # snippets avaliados por lib_eval
# Testa o isolamento por sessão do modo portless (WORKS-60) SEM tocar no host:
# um stub de `portless` no PATH guarda as rotas num diretório temporário e um
# listener local faz o papel de proxy (port_in_use). Cobre:
#   - geração/validação de nomes DNS por sessão e por worker, sem colisão entre
#     duas sessões distintas (inclusive checkouts diferentes);
#   - portas efêmeras por stack (ports.env), reaproveitamento, pinagem do chamador
#     e realocação quando a porta registrada foi tomada por outra stack;
#   - montagem de CORS_ALLOWED_ORIGINS com a origem HTTPS do worker;
#   - registro e remoção SELETIVA de rotas (remover a sessão A não toca na B);
#   - fallback de portas fixas com E2E_USE_PORTLESS=0;
#   - com proxy fora do ar, o registro falha alto em vez de publicar URL http://:1355;
#   - api-start.sh: porta efêmera, CORS e rotas isoladas por componente.
#
# Uso: bash workshop-e2e-stack/scripts/test-portless.sh
#      E2E_TEST_REAL_PORTLESS=1 bash workshop-e2e-stack/scripts/test-portless.sh
#        (roda também um smoke contra o `portless` de verdade: sobe 1 listener,
#         registra a rota da sessão, faz curl pelo proxy HTTPS e remove só ela)
set -uo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$E2E_ROOT/scripts/lib.sh"
REAL_PATH="$PATH"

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

TMP="$(mktemp -d)"
[[ "$TMP" == *" "* ]] && { echo "FAIL: diretório temporário com espaço ($TMP)."; exit 1; }
CLEANUP_PIDS=()
cleanup() {
  local pid f
  # Componentes que a suíte startou rodam em setsid: se o teste falhar no meio,
  # derruba pelos PID files do caso (não deixa proxy/api órfãos na máquina).
  for f in "$TMP"/*/runs/*.pid; do
    [[ -f "$f" ]] || continue
    pid="$(cat "$f" 2>/dev/null || true)"
    [[ -n "$pid" ]] || continue
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in ${CLEANUP_PIDS[@]+"${CLEANUP_PIDS[@]}"}; do
    kill "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP"
}
trap cleanup EXIT

free_port() {
  python3 - <<'PY'
import socket

sock = socket.socket()
try:
    sock.bind(("127.0.0.1", 0))
    print(sock.getsockname()[1])
finally:
    sock.close()
PY
}

wait_port() { # <porta>
  local port="$1"
  for _ in $(seq 1 50); do
    python3 -c "import socket,sys;s=socket.socket();s.settimeout(0.5);sys.exit(0 if s.connect_ex(('127.0.0.1',int(sys.argv[1])))==0 else 1)" "$port" && return 0
    sleep 0.1
  done
  return 1
}

# --- stub do portless ------------------------------------------------------------
# Guarda as rotas em $FAKE_PORTLESS_STATE/routes ("nome<TAB>porta") e as chamadas em
# $FAKE_PORTLESS_STATE/calls. `get --json`/`list --json` imitam o formato da v0.19.0
# (é a fonte de verdade das URLs que o lib.sh consome).
mkdir -p "$TMP/bin"
cat >"$TMP/bin/portless" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
state="${FAKE_PORTLESS_STATE:?FAKE_PORTLESS_STATE não definido}"
mkdir -p "$state"
routes="$state/routes"
touch "$routes"
echo "$*" >>"$state/calls"
case "${1:-}" in
  proxy)
    case "${2:-}" in
      start) : >"$state/proxy.up"; echo "HTTPS/2 proxy started on port 443" ;;
      stop) rm -f "$state/proxy.up"; echo "Proxy stopped." ;;
    esac
    ;;
  alias)
    if [[ "${2:-}" == "--remove" ]]; then
      name="${3:-}"
      if awk -F'\t' -v n="$name" '$1==n{f=1} END{exit !f}' "$routes"; then
        awk -F'\t' -v n="$name" '$1!=n' "$routes" >"$routes.tmp"
        mv "$routes.tmp" "$routes"
        echo "Alias removed: $name"
        exit 0
      fi
      echo "Error: No alias found for \"$name\"." >&2
      exit 1
    fi
    name="${2:-}"; port="${3:-}"
    awk -F'\t' -v n="$name" '$1!=n' "$routes" >"$routes.tmp"
    printf '%s\t%s\n' "$name" "$port" >>"$routes.tmp"
    mv "$routes.tmp" "$routes"
    echo "Alias registered: $name.localhost -> 127.0.0.1:$port"
    ;;
  get)
    name="${2:-}"
    port="$(awk -F'\t' -v n="$name" '$1==n{print $2; exit}' "$routes")"
    if [[ -n "$port" ]]; then
      printf '{"name":"%s","hostname":"%s.localhost","url":"https://%s.localhost","port":%s}\n' \
        "$name" "$name" "$name" "$port"
    else
      printf '{"name":"%s","hostname":"%s.localhost","url":"https://%s.localhost"}\n' \
        "$name" "$name" "$name"
    fi
    ;;
  list)
    printf '{"routes":['
    first=1
    while IFS=$'\t' read -r name port; do
      [[ -n "$name" ]] || continue
      (( first )) || printf ','
      first=0
      printf '{"hostname":"%s.localhost","url":"https://%s.localhost","port":%s}' "$name" "$name" "$port"
    done <"$routes"
    printf ']}\n'
    ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/portless"

# Proxy "no ar" do ponto de vista do lib.sh: o portless real lê $PORTLESS_STATE_DIR/
# proxy.port e checa TCP. Aqui um listener em 127.0.0.1 faz esse papel.
proxy_port="$(free_port)"
python3 -m http.server "$proxy_port" --bind 127.0.0.1 >/dev/null 2>&1 &
CLEANUP_PIDS+=("$!")
wait_port "$proxy_port" || { echo "FAIL: listener de proxy não subiu em :$proxy_port"; exit 1; }
mkdir -p "$TMP/pstate" "$TMP/fake"
printf '%s\n' "$proxy_port" >"$TMP/pstate/proxy.port"
proxy_closed_port="$(free_port)"
routes_file="$TMP/fake/routes"
: >"$routes_file"

# Ambiente de um caso: stub na frente do PATH + estado isolado por diretório.
ENV_ARGS=()
case_args() { # <dir> [VAR=VAL...] -> preenche ENV_ARGS
  local dir="$1"; shift
  ENV_ARGS=(PATH="$TMP/bin:$REAL_PATH" PORTLESS_STATE_DIR="$TMP/pstate" \
    FAKE_PORTLESS_STATE="$TMP/fake" E2E_RUNS_DIR="$dir/runs")
  ENV_ARGS+=("$@")
}
lib_eval() { # <dir> <código bash> [VAR=VAL...]
  local dir="$1" code="$2"; shift 2
  case_args "$dir" "$@"
  env "${ENV_ARGS[@]}" bash -c 'source "$1" >/dev/null; eval "$2"' _ "$LIB" "$code"
}
lib_run() { # <dir> <script|comando> [args...]
  local dir="$1"; shift
  case_args "$dir"
  env "${ENV_ARGS[@]}" bash "$@"
}

echo "1) Sessão: nomes DNS válidos, estáveis e distintos por checkout"
out="$(lib_eval "$TMP/a" '
  printf "%s|%s|%s" "$E2E_SESSION" "$(e2e_route_name 2 web)" "$(e2e_route_name 12 waha)"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID='Sessão A/../x!')"
check "E2E_SESSION_ID sanitizado (não-ASCII vira -)" "sess-o-a-x" "${out%%|*}"
check "rota worker 2 web" "w2-web.sess-o-a-x" "$(cut -d'|' -f2 <<<"$out")"
check "rota worker 12 waha" "w12-waha.sess-o-a-x" "$(cut -d'|' -f3 <<<"$out")"
check_true "rota é label DNS válido" grep -qE '^w12-waha\.[a-z0-9][a-z0-9-]*$' <<<"$(cut -d'|' -f3 <<<"$out")"
sess_a="$(lib_eval "$TMP/a" 'printf %s "$E2E_SESSION"' E2E_USE_PORTLESS=1)"
# Checkout diferente (symlink para o mesmo scripts/) muda o caminho -> muda a sessão.
mkdir -p "$TMP/outro-checkout"
ln -sfn "$E2E_ROOT/scripts" "$TMP/outro-checkout/scripts"
sess_b="$(env E2E_RUNS_DIR="$TMP/b/runs" E2E_USE_PORTLESS=1 bash -c '
  source "$1" >/dev/null; printf %s "$E2E_SESSION"' _ "$TMP/outro-checkout/scripts/lib.sh")"
check_true "sessões de checkouts distintos diferem" test "$sess_a" != "$sess_b"
check_true "sessão padrão vem do diretório do checkout" grep -qE '^outro-checkout-[0-9a-f]{6}$' <<<"$sess_b"

echo "2) Portas efêmeras por stack (ports.env), reuso e pinagem"
out="$(lib_eval "$TMP/p1" '
  printf "%s %s %s %s" "$E2E_API_PORT" "$E2E_PROXY_PORT" "$E2E_WEB_PORT" "$E2E_WAHA_PORT"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=persist)"
read -r p_api p_proxy p_web p_waha <<<"$out"
check_true "4 portas numéricas" bash -c "for p in $p_api $p_proxy $p_web $p_waha; do [[ \$p =~ ^[0-9]+$ ]] || exit 1; done"
check "4 portas distintas" "4" "$(printf '%s\n' "$p_api" "$p_proxy" "$p_web" "$p_waha" | sort -u | wc -l | tr -d ' ')"
check "ports.env com 4 linhas" "4" "$(grep -c '^E2E_' "$TMP/p1/runs/ports.env")"
out="$(lib_eval "$TMP/p1" 'printf %s "$E2E_API_PORT"' E2E_USE_PORTLESS=1 E2E_SESSION_ID=persist)"
check "porta reaproveitada entre comandos" "$p_api" "$out"
out="$(lib_eval "$TMP/p1" 'printf %s "$E2E_API_PORT"' E2E_USE_PORTLESS=1 E2E_SESSION_ID=persist E2E_API_PORT=19999)"
check "porta exportada pelo chamador vence" "19999" "$out"

echo "3) CORS: origem HTTPS do worker + legado + extras, sem duplicatas"
out="$(lib_eval "$TMP/cors" '
  printf "%s|%s" "$(e2e_cors_origins)" "$E2E_WEB_PORT"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=cors \
  E2E_CORS_EXTRA_ORIGINS='https://extra.example, http://localhost:3000')"
cors="${out%%|*}"; cors_web_port="${out##*|}"
check_true "CORS tem a rota HTTPS do web" grep -q 'https://w1-web.cors.localhost' <<<"$cors"
check_true "CORS tem o loopback do worker" grep -q "http://localhost:$cors_web_port" <<<"$cors"
check_true "CORS preserva E2E_CORS_EXTRA_ORIGINS" grep -q 'https://extra.example' <<<"$cors"
check "CORS sem duplicatas (:3000)" "1" "$(tr ',' '\n' <<<"$cors" | grep -cx 'http://localhost:3000')"
legacy_cors="$(lib_eval "$TMP/cors2" 'e2e_cors_origins' E2E_USE_PORTLESS=0)"
check "CORS legado: portas fixas, nenhuma rota" "http://localhost:3000,http://127.0.0.1:3000" "$legacy_cors"

echo "4) Registro e remoção SELETIVA de rotas por sessão"
lib_eval "$TMP/reg-a" '
  e2e_route_register 1 api 15001 >/dev/null
  e2e_route_register 1 web 15002 --upstream http://127.0.0.1:15002 >/dev/null
  E2E_WORKER=2 e2e_route_register 2 api 15003 >/dev/null
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=sess-a
lib_eval "$TMP/reg-b" 'e2e_route_register 1 api 15004 >/dev/null' E2E_USE_PORTLESS=1 E2E_SESSION_ID=sess-b
check "4 rotas registradas (3 de A + 1 de B)" "4" "$(wc -l <"$routes_file" | tr -d ' ')"
check_true "rota da sessão B registrada" grep -qx 'w1-api.sess-b	15004' "$routes_file"
check_true "alias do web de A levou --upstream" grep -q 'w1-web.sess-a 15002 --upstream http://127.0.0.1:15002' "$TMP/fake/calls"
out="$(lib_eval "$TMP/reg-a" '
  e2e_routes_teardown_session >/dev/null
  e2e_routes_teardown_session >/dev/null   # idempotente
  wc -l <"$FAKE_PORTLESS_STATE/routes"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=sess-a)"
check "teardown da sessão A deixa só a rota de B" "1" "$(tr -d ' ' <<<"$out")"
check_true "a rota que sobrou é a de B" grep -qx 'w1-api.sess-b	15004' "$routes_file"
check_true "registry de A esvaziado" test ! -s "$TMP/reg-a/runs/portless.routes"

echo "5) Fallback de portas fixas com E2E_USE_PORTLESS=0"
out="$(lib_eval "$TMP/legacy" '
  e2e_route_register 1 api 8085
  printf "%s|%s|%s|%s|%s" "$E2E_PORTLESS" "$E2E_API_PORT" "$(e2e_web_url)" "$(e2e_proxy_url)" \
    "$([[ -f $E2E_PORTS_FILE ]] && echo ports.env || echo sem-ports)"
' E2E_USE_PORTLESS=0 E2E_SESSION_ID=legacy)"
check "modo legado (E2E_PORTLESS=0)" "0" "$(cut -d'|' -f1 <<<"$out")"
check "porta da API fixa do .env" "8085" "$(cut -d'|' -f2 <<<"$out")"
check "URL do web legada" "http://localhost:3000" "$(cut -d'|' -f3 <<<"$out")"
check "URL do proxy legada" "http://127.0.0.1:8086" "$(cut -d'|' -f4 <<<"$out")"
check "nenhum ports.env no modo legado" "sem-ports" "$(cut -d'|' -f5 <<<"$out")"
check "nenhuma rota registrada no modo legado" "0" "$(grep -c 'legacy' "$routes_file" | head -1)"

echo "6) Porta efêmera tomada por outra stack é realocada (porta pinada não)"
lib_eval "$TMP/busy" ':' E2E_USE_PORTLESS=1 E2E_SESSION_ID=busy
busy_port="$(sed -n 's/^E2E_API_PORT=//p' "$TMP/busy/runs/ports.env")"
python3 -m http.server "$busy_port" --bind 127.0.0.1 >/dev/null 2>&1 &
CLEANUP_PIDS+=("$!")
wait_port "$busy_port" || { echo "FAIL: porta ocupada $busy_port não subiu"; exit 1; }
out="$(lib_eval "$TMP/busy" '
  e2e_port_reserve E2E_API_PORT api >/dev/null 2>&1
  printf "%s %s" "$?" "$E2E_API_PORT"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=busy)"
check "reserve devolve 0 (porta livre)" "0" "$(cut -d' ' -f1 <<<"$out")"
check_true "porta realocada difere da ocupada ($busy_port)" test "$(cut -d' ' -f2 <<<"$out")" != "$busy_port"
check "nova porta persistida em ports.env" "$(cut -d' ' -f2 <<<"$out")" "$(sed -n 's/^E2E_API_PORT=//p' "$TMP/busy/runs/ports.env")"
pinned="$(lib_eval "$TMP/busy" '
  if e2e_port_reserve E2E_API_PORT api; then echo livre; else echo ocupada; fi
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=busy E2E_API_PORT="$busy_port")"
check "porta pinada e ocupada continua erro" "ocupada" "$pinned"

echo "7) Sem proxy no ar o registro falha alto (nunca publica http://host:1355)"
mkdir -p "$TMP/pstate-down"
printf '%s\n' "$proxy_closed_port" >"$TMP/pstate-down/proxy.port"
out="$(lib_eval "$TMP/down" '
  if e2e_route_register 1 api 15001 >/dev/null 2>&1; then rc=0; else rc=1; fi
  printf "%s|%s|%s" "$rc" \
    "$(awk "/proxy start/{n++} END{print n+0}" "$FAKE_PORTLESS_STATE/calls" 2>/dev/null)" \
    "$(awk "END{print NR+0}" "$FAKE_PORTLESS_STATE/routes" 2>/dev/null)"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=down \
  PORTLESS_STATE_DIR="$TMP/pstate-down" FAKE_PORTLESS_STATE="$TMP/fake-down")"
check "registro recusado" "1" "$(cut -d'|' -f1 <<<"$out")"
check_true "tentou subir o proxy (proxy start)" test "$(cut -d'|' -f2 <<<"$out")" -ge 1
check "nenhuma rota registrada" "0" "$(cut -d'|' -f3 <<<"$out")"

echo "8) Sessões simultâneas não compartilham rota nem porta"
out="$(lib_eval "$TMP/iso-a" '
  printf "%s|%s|%s|%s" "$(e2e_route_name 1 api)" "$(e2e_route_name 1 web)" "$E2E_API_PORT" "$E2E_WEB_PORT"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=iso-a)"
out_b="$(lib_eval "$TMP/iso-b" '
  printf "%s|%s|%s|%s" "$(e2e_route_name 1 api)" "$(e2e_route_name 1 web)" "$E2E_API_PORT" "$E2E_WEB_PORT"
' E2E_USE_PORTLESS=1 E2E_SESSION_ID=iso-b)"
for i in 1 2 3 4; do
  check_true "campo $i difere entre as sessões" test "$(cut -d'|' -f"$i" <<<"$out")" != "$(cut -d'|' -f"$i" <<<"$out_b")"
done

echo "9) api-start.sh: porta efêmera, CORS com a rota HTTPS e rotas isoladas"
# API falsa: um gradlew que sobe um servidor mínimo respondendo /actuator/health e
# gravando SERVER_PORT/CORS_ALLOWED_ORIGINS — exercita a fiação do api-start.sh sem
# compilar nada. O api-stop.sh remove SÓ a rota da API: o waha-group.sh religa a API
# com web e proxy no ar, então as rotas deles não podem cair junto.
mkdir -p "$TMP/fakeapi"
cat >"$TMP/fakeapi/gradlew" <<'SH'
#!/usr/bin/env bash
exec python3 "$FAKE_API_PY"
SH
chmod +x "$TMP/fakeapi/gradlew"
cat >"$TMP/fakeapi/api.py" <<'API'
import http.server
import json
import os

with open(os.environ["FAKE_API_OUT"], "w", encoding="utf-8") as fh:
    json.dump({"server_port": os.environ.get("SERVER_PORT"),
               "cors": os.environ.get("CORS_ALLOWED_ORIGINS")}, fh)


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


http.server.ThreadingHTTPServer(("127.0.0.1", int(os.environ["SERVER_PORT"])), Handler).serve_forever()
API
api_case() { # <script|comando> [args...]
  case_args "$TMP/api" E2E_USE_PORTLESS=1 E2E_SESSION_ID=api-e2e \
    FAKE_API_PY="$TMP/fakeapi/api.py" FAKE_API_OUT="$TMP/fakeapi/out.json"
  env "${ENV_ARGS[@]}" bash "$@"
}
api_case "$E2E_ROOT/scripts/proxy-start.sh" >/dev/null 2>&1
case_args "$TMP/api" E2E_USE_PORTLESS=1 E2E_SESSION_ID=api-e2e E2E_API_MODE=bootrun \
  E2E_PHOTOS_STORAGE=0 \
  FAKE_API_PY="$TMP/fakeapi/api.py" FAKE_API_OUT="$TMP/fakeapi/out.json"
env "${ENV_ARGS[@]}" bash "$E2E_ROOT/scripts/api-start.sh" "$TMP/fakeapi" >/dev/null 2>&1
api_out="$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["server_port"], d["cors"])' "$TMP/fakeapi/out.json" 2>/dev/null || echo FALHOU)"
api_port="${api_out%% *}"; api_cors="${api_out#* }"
check_true "API subiu na porta efêmera de ports.env" grep -qx "E2E_API_PORT=$api_port" "$TMP/api/runs/ports.env"
check_true "CORS da API tem a rota HTTPS do web" grep -q 'https://w1-web.api-e2e.localhost' <<<"$api_cors"
check_true "rota da API registrada na porta efêmera" grep -qx "w1-api.api-e2e	$api_port" "$routes_file"
api_case "$E2E_ROOT/scripts/api-stop.sh" >/dev/null 2>&1 || true
check "api-stop remove só a rota da API" "0" "$(grep -c 'w1-api[.]api-e2e' "$routes_file" | head -1)"

echo "9b) regressão: PORTLESS_INFO com E2E_USE_PORTLESS=0 não aborta sob set -e"
rc=0
out="$(E2E_USE_PORTLESS=0 bash -euo pipefail -c '
  PORTLESS_INFO="$(bash -c '\''source "$1" >/dev/null; if [[ "$E2E_PORTLESS" == 1 ]]; then printf "%s" "$E2E_SESSION"; fi'\'' _ "$1")"
  printf "ok:%s" "$PORTLESS_INFO"
' _ "$E2E_ROOT/scripts/lib.sh" 2>&1)" || rc=$?
check "PORTLESS_INFO com E2E_USE_PORTLESS=0 sai 0" "0" "$rc"
check "PORTLESS_INFO vazio em modo legado" "ok:" "$out"
check_true "rota do proxy sobrevive ao api-stop (waha-group religa a API)" \
  grep -qx "w1-proxy.api-e2e	$(sed -n 's/^E2E_PROXY_PORT=//p' "$TMP/api/runs/ports.env")" "$routes_file"
api_case "$E2E_ROOT/scripts/proxy-stop.sh" >/dev/null 2>&1 || true
check "proxy-stop remove só a rota do proxy" "0" "$(grep -c 'w1-proxy[.]api-e2e' "$routes_file" | head -1)"

if [[ "${E2E_TEST_REAL_PORTLESS:-0}" == "1" ]]; then
  echo "10) Smoke contra o portless real (HTTPS .localhost -> loopback)"
  echo "ok-real" >"$TMP/real-probe.txt"
  real_port="$(free_port)"
  ( cd "$TMP" && exec python3 -m http.server "$real_port" --bind 127.0.0.1 >/dev/null 2>&1 ) &
  CLEANUP_PIDS+=("$!")
  wait_port "$real_port" || { echo "FAIL: upstream real não subiu em :$real_port"; exit 1; }
  smoke_session="smoke-$$"
  out="$(env -u PORTLESS_STATE_DIR -u FAKE_PORTLESS_STATE PATH="$REAL_PATH" \
    E2E_RUNS_DIR="$TMP/real/runs" E2E_USE_PORTLESS=1 E2E_SESSION_ID="$smoke_session" bash -c '
    source "$1" >/dev/null
    e2e_route_register 1 web "$2" --upstream "http://127.0.0.1:$2" >/dev/null 2>&1 || exit 1
    url="$(e2e_web_url)"
    body="$(curl -fsS --max-time 10 "$url/real-probe.txt" 2>/dev/null | head -1)"
    got="$(portless get "w1-web.$E2E_SESSION" --json --no-worktree | python3 -c "import json,sys;print(json.load(sys.stdin)[\"url\"])")"
    e2e_routes_teardown_session >/dev/null
    printf "%s|%s|%s" "$url" "$body" "$got"
  ' _ "$LIB" "$real_port")"
  real_url="${out%%|*}"; rest="${out#*|}"; real_body="${rest%%|*}"; real_get="${rest##*|}"
  check_true "URL é a rota HTTPS da sessão ($real_url)" grep -qE "^https://w1-web\.$smoke_session\.localhost$" <<<"$real_url"
  check "URL casa com portless get" "$real_url" "$real_get"
  check "conteúdo veio do upstream" "ok-real" "$real_body"
  check "rota da sessão removida no teardown" "0" \
    "$(portless list --json 2>/dev/null | grep -c "w1-web\.$smoke_session" | head -1)"
fi

if (( fails > 0 )); then
  echo "test-portless.sh FAILED ($fails)"
  exit 1
fi
echo "test-portless.sh OK"
