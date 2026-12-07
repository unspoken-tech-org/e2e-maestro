#!/usr/bin/env bash
# Testes offline do run-matrix.sh (WORKS-73).
#
# Stubs em mktemp -d para api/proxy/web start+stop, run-suite.sh e lib.sh (saúde do w1
# e banco lidos de arquivos de estado). Nada de Docker, Java, Flutter ou portless — e
# db-up/db-down/db-recreate/stack-down têm stubs que registram chamada para provar que
# o wrapper nunca os executa. Roda no check-e2e.sh.
set -uo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$E2E_ROOT/scripts/run-matrix.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

STUB="$TMP/stub"
API="$TMP/api"
FRONT="$TMP/front"
mkdir -p "$STUB" "$API" "$FRONT"
export STUB_ROOT="$STUB"

# --- Stubs -------------------------------------------------------------------------
# Estado de $STUB_STATE: <comp>.up (saudável), db.down (banco fora), suite.rc (exit do
# run-suite.sh), calls.log (ordem exata das chamadas), run-suite.args / run-suite.env.
cat >"$STUB/lib.sh" <<'EOF'
# lib.sh stub: saúde do w1 e banco lidos de arquivos de estado (testes offline).
E2E_ROOT="$STUB_ROOT"
RUNS_DIR="$STUB_ROOT/.runs"
E2E_DB_HOST=127.0.0.1
E2E_DB_PORT=5545
E2E_DB_NAME=workshop_db
E2E_DB_USER=workshop_admin
E2E_DB_PASSWORD=pass
mkdir -p "$RUNS_DIR"
_stub_log() { printf '%s\n' "$1" >>"$STUB_STATE/calls.log"; }
e2e_api_healthy()   { [[ -f "$STUB_STATE/api.up" ]]; }
e2e_proxy_healthy() { [[ -f "$STUB_STATE/proxy.up" ]]; }
e2e_web_healthy()   { [[ -f "$STUB_STATE/web.up" ]]; }
e2e_psql() {
  _stub_log psql
  [[ ! -f "$STUB_STATE/db.down" ]] || return 2
  printf '1\n'
}
EOF

# Start/stop por componente. `<comp>-start.sh` falha se existir `fail-<comp>-start` no
# estado (caso 10: falha no meio do bootstrap).
# shellcheck disable=SC2016 # $STUB_STATE expande em runtime, não na geração do stub
for comp in api proxy web; do
  printf '#!/usr/bin/env bash\necho "%s-start" >>"$STUB_STATE/calls.log"\n[[ ! -f "$STUB_STATE/fail-%s-start" ]] || exit 1\ntouch "$STUB_STATE/%s.up"\n' \
    "$comp" "$comp" "$comp" >"$STUB/$comp-start.sh"
  printf '#!/usr/bin/env bash\necho "%s-stop" >>"$STUB_STATE/calls.log"\nrm -f "$STUB_STATE/%s.up"\n' \
    "$comp" "$comp" >"$STUB/$comp-stop.sh"
done

# Stubs que NUNCA podem ser chamados pelo wrapper: registram a chamada proibida.
# shellcheck disable=SC2016 # $STUB_STATE expande em runtime
for forbidden in db-up db-down db-recreate db-seed stack-down stack-up; do
  printf '#!/usr/bin/env bash\necho "%s" >>"$STUB_STATE/calls.log"\nexit 0\n' \
    "$forbidden" >"$STUB/$forbidden.sh"
done

cat >"$STUB/run-suite.sh" <<'EOF'
#!/usr/bin/env bash
printf 'run-suite %s\n' "$*" >>"$STUB_STATE/calls.log"
printf '%s\n' "$*" >"$STUB_STATE/run-suite.args"
env | LC_ALL=C sort >"$STUB_STATE/run-suite.env"
[[ ! -f "$STUB_STATE/suite.rc" ]] || exit "$(cat "$STUB_STATE/suite.rc")"
exit 0
EOF
chmod +x "$STUB"/*.sh

# --- Helpers -----------------------------------------------------------------------
fails=0
check() { # <descrição> <esperado> <obtido>
  if [[ "$2" == "$3" ]]; then echo "ok   $1 ($3)"; else echo "FAIL $1: esperado '$2', obtido '$3'"; fails=$((fails + 1)); fi
}
check_has() { # <descrição> <texto> <arquivo>
  if grep -qF -- "$2" "$3"; then echo "ok   $1"; else echo "FAIL $1: '$2' ausente em ${3#"$TMP"/}"; fails=$((fails + 1)); fi
}

new_case() { # <nome> -> cria estado limpo e imprime o caminho
  local st="$TMP/$1"
  mkdir -p "$st"
  : >"$st/calls.log"
  printf '%s\n' "$st"
}

matrix_run() { # <estado> [args...] -> exit em <estado>/rc, saída em <estado>/out.log
  local st="$1"; shift
  STUB_STATE="$st" E2E_MATRIX_SCRIPTS_DIR="$STUB" bash "$SCRIPT" "$@" >"$st/out.log" 2>&1
  echo $? >"$st/rc"
}

seq_of() { # <estado> -> chamadas em uma linha, na ordem
  tr '\n' ' ' <"$1/calls.log" | sed 's/ *$//'
}

# --- Caso 1: --dry-run não toca no w1 nem no banco; repassa tudo ---------------------
st="$(new_case c1)"
touch "$st/db.down" # se o wrapper sondar o banco, o dry-run morre
matrix_run "$st" --dry-run --jobs 4 --api-dir "$API" --front-dir "$FRONT" --session s1 base A
check "Caso 1: exit 0" "0" "$(cat "$st/rc")"
check "Caso 1: só run-suite (nem psql, nem start/stop)" \
  "run-suite --jobs 4 --dry-run base A" "$(seq_of "$st")"
check "Caso 1: argv repassado ao run-suite" "--jobs 4 --dry-run base A" \
  "$(cat "$st/run-suite.args")"
check_has "Caso 1: API_DIR exportado" "API_DIR=$API" "$st/run-suite.env"
check_has "Caso 1: FRONT_DIR exportado" "FRONT_DIR=$FRONT" "$st/run-suite.env"
check_has "Caso 1: E2E_SESSION_ID exportado" "E2E_SESSION_ID=s1" "$st/run-suite.env"
check_has "Caso 1: E2E_WEB_MODE default" "E2E_WEB_MODE=profile" "$st/run-suite.env"

# --- Caso 2: w1 desligado + suíte verde: sobe tudo e derruba o que subiu -------------
st="$(new_case c2)"
matrix_run "$st" --jobs 2 --api-dir "$API" --front-dir "$FRONT" base
check "Caso 2: exit 0" "0" "$(cat "$st/rc")"
check "Caso 2: sobe api/proxy/web, roda e derruba na ordem inversa" \
  "psql api-start proxy-start web-start run-suite --jobs 2 base web-stop proxy-stop api-stop" "$(seq_of "$st")"

# --- Caso 3: run-suite.sh falha: cleanup roda e o exit code é propagado --------------
st="$(new_case c3)"
echo 1 >"$st/suite.rc"
matrix_run "$st" --jobs 2 base
check "Caso 3: exit 1 preservado" "1" "$(cat "$st/rc")"
check "Caso 3: cleanup completo mesmo em falha" \
  "psql api-start proxy-start web-start run-suite --jobs 2 base web-stop proxy-stop api-stop" "$(seq_of "$st")"

# --- Caso 4a: w1 inteiro saudável: nada sobe, nada é derrubado ----------------------
st="$(new_case c4a)"
touch "$st/api.up" "$st/proxy.up" "$st/web.up"
matrix_run "$st" --jobs 3 base
check "Caso 4a: exit 0" "0" "$(cat "$st/rc")"
check "Caso 4a: reaproveita o w1 inteiro" "psql run-suite --jobs 3 base" "$(seq_of "$st")"

# --- Caso 4b: w1 parcial (api de pé): sobe só proxy/web e derruba só esses ----------
st="$(new_case c4b)"
touch "$st/api.up"
matrix_run "$st" --jobs 3 base
check "Caso 4b: exit 0" "0" "$(cat "$st/rc")"
check "Caso 4b: só os faltantes sobem e só eles são parados" \
  "psql proxy-start web-start run-suite --jobs 3 base web-stop proxy-stop" "$(seq_of "$st")"

# --- Caso 5: --keep-w1 sobe os faltantes e não derruba nada -------------------------
st="$(new_case c5)"
matrix_run "$st" --keep-w1 --jobs 2 base
check "Caso 5: exit 0" "0" "$(cat "$st/rc")"
check "Caso 5: sem nenhum *-stop" \
  "psql api-start proxy-start web-start run-suite --jobs 2 base" "$(seq_of "$st")"

# --- Caso 6: validação falha rápido, antes de subir qualquer processo ---------------
st="$(new_case c6a)"
matrix_run "$st" --api-dir "$TMP/caminho/inexistente" --jobs 4 base
check "Caso 6a: --api-dir inexistente falha" "2" "$(cat "$st/rc")"
check "Caso 6a: nenhuma chamada" "" "$(seq_of "$st")"
check_has "Caso 6a: mensagem cita --api-dir" "--api-dir" "$st/out.log"

st="$(new_case c6b)"
matrix_run "$st" --web-mode invalido --jobs 4 base
check "Caso 6b: --web-mode inválido falha" "2" "$(cat "$st/rc")"
check "Caso 6b: nenhuma chamada" "" "$(seq_of "$st")"
check_has "Caso 6b: mensagem cita --web-mode" "--web-mode inválido" "$st/out.log"

# --- Caso 7: ajuda e repasse de flags (--ref/--front-ref/--keep-workers, --) ---------
st="$(new_case c7)"
matrix_run "$st" --help
check "Caso 7: --help exit 0" "0" "$(cat "$st/rc")"
check_has "Caso 7: ajuda lista --api-dir" "--api-dir DIR" "$st/out.log"
check "Caso 7: --help não chama nada" "" "$(seq_of "$st")"

matrix_run "$st" --dry-run --ref feature/x --front-ref feature/y --keep-workers --jobs 3 base
check "Caso 7: flags extras vão intactas para o run-suite" \
  "--jobs 3 --dry-run --ref feature/x --front-ref feature/y --keep-workers base" \
  "$(cat "$st/run-suite.args")"

matrix_run "$st" --dry-run -- --jobs 2 base
check "Caso 7: --jobs depois de -- vence sem duplicar a flag" \
  "--dry-run --jobs 2 base" "$(cat "$st/run-suite.args")"

# --- Caso 8: banco inacessível = falha cedo pedindo db-up.sh -----------------------
st="$(new_case c8)"
touch "$st/db.down"
matrix_run "$st" --jobs 2 base
check "Caso 8: exit 2" "2" "$(cat "$st/rc")"
check "Caso 8: só a sonda do banco, nenhum start" "psql" "$(seq_of "$st")"
check_has "Caso 8: orienta db-up.sh" "bash e2e-maestro/scripts/db-up.sh" "$st/out.log"

# --- Caso 9: E2E_MATRIX_SKIP_HEALTH=1 trata tudo como fora do ar --------------------
st="$(new_case c9)"
touch "$st/api.up" "$st/proxy.up" "$st/web.up"
STUB_STATE="$st" E2E_MATRIX_SCRIPTS_DIR="$STUB" E2E_MATRIX_SKIP_HEALTH=1 \
  bash "$SCRIPT" --jobs 2 base >"$st/out.log" 2>&1
echo $? >"$st/rc"
check "Caso 9: exit 0" "0" "$(cat "$st/rc")"
check "Caso 9: sem sondar saúde, sobe e derruba os três" \
  "psql api-start proxy-start web-start run-suite --jobs 2 base web-stop proxy-stop api-stop" "$(seq_of "$st")"

# --- Caso 10: falha no meio do bootstrap: derruba só o que já tinha subido ---------
st="$(new_case c10a)"
touch "$st/fail-api-start"
matrix_run "$st" --jobs 2 base
check "Caso 10a: exit != 0" "1" "$(cat "$st/rc")"
check "Caso 10a: sem componente no ar, nenhum stop" "psql api-start" "$(seq_of "$st")"
check_has "Caso 10a: mensagem aponta o log" "falha ao subir o api do w1" "$st/out.log"

st="$(new_case c10b)"
touch "$st/fail-web-start"
matrix_run "$st" --jobs 2 base
check "Caso 10b: exit != 0" "1" "$(cat "$st/rc")"
check "Caso 10b: para só api/proxy que esta execução subiu" \
  "psql api-start proxy-start web-start proxy-stop api-stop" "$(seq_of "$st")"

# --- Nenhum script proibido (container compartilhado) em nenhum caso ----------------
banned="$(grep -hE '^(db-up|db-down|db-recreate|db-seed|stack-down|stack-up)$' "$TMP"/c*/calls.log | sort -u | tr '\n' ' ' | sed 's/ *$//')"
check "Nenhum caso chama db-*/stack-down/stack-up" "" "$banned"

if (( fails > 0 )); then
  echo "test-run-matrix.sh: $fails falha(s)"
  exit 1
fi
echo "test-run-matrix.sh: OK"
