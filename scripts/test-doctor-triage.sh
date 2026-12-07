#!/usr/bin/env bash
# Testes 100% offline do contexto de stack do scripts/doctor.sh (--context-only) e das
# dicas determinísticas (seção 4) do scripts/triage.sh — WORKS-74.
#
# Nada toca a stack: sem DB, API, Proxy, Flutter Web e sem Maestro. Só bash + fixtures
# temporárias de .runs/maestro-out (mktemp -d), que é o que o triage.sh lê.
#
#   - doctor.sh --context-only imprime cabeçalho + contexto efetivo (WEB_MODE, SESSION,
#     PORTLESS, WEB_URL/PROXY_URL, POINTER_MOVE_MODE, MAESTRO) e sai 0 sem checks;
#   - triage.sh só emite "=== 4. DICAS DETERMINÍSTICAS ===" quando um sinal casa, e com a
#     dica certa: foco/texto -> MAESTRO_WEB_POINTER_MOVE_MODE=fixed; seletor -> semantics-index.sh.
#
# Uso: bash e2e-maestro/scripts/test-doctor-triage.sh
set -uo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOCTOR="$E2E_ROOT/scripts/doctor.sh"
TRIAGE="$E2E_ROOT/scripts/triage.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/doctor-triage-test.XXXXXX")"
FAILED=0

cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

ok() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  FAILED=1
}
note() { printf '       %s\n' "$1"; }

OUT=""
RC=0

# capture <comando...>: roda e guarda stdout+stderr em $OUT e o exit code em $RC.
capture() {
  OUT="$("$@" 2>&1)"
  RC=$?
}

# Env limpo: nada do chamador (MAESTRO_BIN, modo do pointer, sessão, portless) vaza
# para as asserções. E2E_USE_PORTLESS=0 mantém as URLs fixas, sem chamar o portless.
doctor_env() { # <runs-dir> [VAR=valor...]
  local runs="$1"
  shift
  env -u MAESTRO_BIN -u E2E_USE_STOCK_MAESTRO -u E2E_FORK_DIR \
    -u MAESTRO_WEB_POINTER_MOVE_MODE -u E2E_WEB_MODE -u E2E_SESSION_ID \
    -u E2E_WORKER -u E2E_PORTLESS \
    E2E_RUNS_DIR="$runs" E2E_USE_PORTLESS=0 \
    "$@" \
    bash "$DOCTOR" --context-only
}

triage_env() { # <runs-dir>
  env -u E2E_PORTLESS E2E_RUNS_DIR="$1" E2E_USE_PORTLESS=0 bash "$TRIAGE"
}

contains() { # <descrição> <texto esperado>
  if grep -qF -- "$2" <<<"$OUT"; then
    ok "$1"
  else
    fail "$1 (faltou '$2')"
    note "--- saída ---"
    while IFS= read -r line; do note "$line"; done <<<"$OUT"
  fi
}

not_contains() { # <descrição> <texto proibido>
  if grep -qF -- "$2" <<<"$OUT"; then
    fail "$1 (não deveria citar '$2')"
    note "--- saída ---"
    while IFS= read -r line; do note "$line"; done <<<"$OUT"
  else
    ok "$1"
  fi
}

expect_rc() { # <descrição> <exit code esperado>
  if [[ "$RC" == "$2" ]]; then
    ok "$1 (exit $RC)"
  else
    fail "$1 (exit $RC, esperado $2)"
    note "--- saída ---"
    while IFS= read -r line; do note "$line"; done <<<"$OUT"
  fi
}

# commands.json de um flow dentro de um run do maestro-out (formato real do Maestro:
# <runs>/maestro-out/<run>/<flow>/commands.json).
flow_fixture() { # <runs-dir> <run> <flow> <json>
  local dir="$1/maestro-out/$2/$3"
  mkdir -p "$dir"
  printf '%s\n' "$4" >"$dir/commands.json"
}

echo "== doctor.sh --context-only: contexto efetivo (modo/sessão/pointer customizados) =="
capture doctor_env "$TMP/runs-doc1" \
  E2E_WEB_MODE=profile E2E_SESSION_ID=test-sess MAESTRO_WEB_POINTER_MOVE_MODE=fixed
expect_rc "caso 1: --context-only sai 0 sem stack" 0
contains "caso 1: WEB_MODE=profile" "WEB_MODE=profile"
contains "caso 1: SESSION=test-sess" "SESSION=test-sess"
contains "caso 1: POINTER_MOVE_MODE=fixed" "POINTER_MOVE_MODE=fixed"
contains "caso 1: WEB_URL=" "WEB_URL="
contains "caso 1: PROXY_URL=" "PROXY_URL="
not_contains "caso 1: não roda os checks de DB/API/Proxy/Web" "[OK]"

echo
echo "== doctor.sh --context-only: defaults (sem override do chamador) =="
capture doctor_env "$TMP/runs-doc2"
expect_rc "caso 2: --context-only sai 0" 0
contains "caso 2: POINTER_MOVE_MODE=selective" "POINTER_MOVE_MODE=selective"
contains "caso 2: WEB_MODE=profile" "WEB_MODE=profile"
contains "caso 2: MAESTRO resolvido" "MAESTRO="

echo
echo "== triage.sh: seletor ausente => dica de Semantics (sem dica de pointer move) =="
flow_fixture "$TMP/runs-tri-selector" "2026-01-01_000000" "flow_selector" '[
 {"command":{"tapOnCommand":{"selector":{"idRegex":"foo_btn"}}},"metadata":{"status":"COMPLETED","sequenceNumber":0}},
 {"command":{"assertConditionCommand":{"condition":{"visible":{"idRegex":"foo_btn"}}}},"metadata":{"status":"FAILED","sequenceNumber":1,"error":{"message":"Element not found: id: foo_btn"}}}
]'
capture triage_env "$TMP/runs-tri-selector"
expect_rc "caso 3: triage sai 0" 0
contains "caso 3: seções 1..3 preservadas" "=== 1. MAESTRO (última execução) ==="
contains "caso 3: seção de API log preservada" "=== 3. API LOG"
contains "caso 3: emite a seção 4" "=== 4. DICAS DETERMINÍSTICAS ==="
contains "caso 3: cita semantics-index.sh" "semantics-index.sh"
not_contains "caso 3: não cita o teste de pointer move" "MAESTRO_WEB_POINTER_MOVE_MODE=fixed"

echo
echo "== triage.sh: inputText/erro de foco => dica de pointer move fixed =="
flow_fixture "$TMP/runs-tri-focus" "2026-01-02_000000" "flow_focus" '[
 {"command":{"tapOnCommand":{"selector":{"idRegex":"login.cpf"}}},"metadata":{"status":"COMPLETED","sequenceNumber":0}},
 {"command":{"inputTextCommand":{"inputText":"123","label":"CPF"}},"metadata":{"status":"FAILED","sequenceNumber":1,"error":{"message":"Unable to type: element is not focused"}}}
]'
capture triage_env "$TMP/runs-tri-focus"
expect_rc "caso 4: triage sai 0" 0
contains "caso 4: emite a seção 4" "=== 4. DICAS DETERMINÍSTICAS ==="
contains "caso 4: cita MAESTRO_WEB_POINTER_MOVE_MODE=fixed" "MAESTRO_WEB_POINTER_MOVE_MODE=fixed"

echo
echo "== triage.sh: flow sem falha => nenhuma dica (sem ruído) =="
flow_fixture "$TMP/runs-tri-pass" "2026-01-03_000000" "flow_pass" '[
 {"command":{"tapOnCommand":{"selector":{"idRegex":"drawer.home"}}},"metadata":{"status":"COMPLETED","sequenceNumber":0}},
 {"command":{"inputTextCommand":{"inputText":"123","label":"CPF"}},"metadata":{"status":"COMPLETED","sequenceNumber":1}},
 {"command":{"assertConditionCommand":{"condition":{"visible":{"idRegex":"home.title"}}}},"metadata":{"status":"COMPLETED","sequenceNumber":2}}
]'
capture triage_env "$TMP/runs-tri-pass"
expect_rc "caso 5: triage sai 0" 0
contains "caso 5: flow classificado como PASS" "[PASS] flow_pass"
not_contains "caso 5: não emite a seção 4" "=== 4. DICAS DETERMINÍSTICAS ==="

echo
echo "== doctor.sh --context-only: read-only mesmo em modo portless (não cria RUNS_DIR/ports.env) =="
RO_RUNS="$TMP/runs-doc-ro-never-created"
capture env -u MAESTRO_BIN -u E2E_USE_STOCK_MAESTRO -u E2E_FORK_DIR \
  -u MAESTRO_WEB_POINTER_MOVE_MODE -u E2E_WEB_MODE -u E2E_SESSION_ID \
  -u E2E_WORKER -u E2E_PORTLESS -u E2E_USE_PORTLESS \
  E2E_RUNS_DIR="$RO_RUNS" bash "$DOCTOR" --context-only
expect_rc "caso 6: --context-only read-only sai 0" 0
if [[ ! -e "$RO_RUNS" ]]; then
  ok "caso 6: não criou RUNS_DIR nem ports.env"
else
  fail "caso 6: doctor.sh --context-only criou $RO_RUNS (violou read-only)"
fi

echo
echo "== triage.sh: múltiplas falhas pareia seq e desc corretos + sem falso positivo em 'focus' no id =="
flow_fixture "$TMP/runs-tri-multi" "2026-01-04_000000" "flow_multi" '[
 {"command":{"inputTextCommand":{"inputText":"123","label":"CPF"}},"metadata":{"status":"FAILED","sequenceNumber":1,"error":{"message":"Unable to type"}}},
 {"command":{"assertConditionCommand":{"condition":{"visible":{"idRegex":"save_btn"}}}},"metadata":{"status":"FAILED","sequenceNumber":2,"error":{"message":"Element not found: id: save_btn"}}}
]'
capture triage_env "$TMP/runs-tri-multi"
expect_rc "caso 7a: triage multi-falha sai 0" 0
contains "caso 7a: seq=1 pareado com inputTextCommand" "flow_multi seq=1: inputTextCommand"
not_contains "caso 7a: seq=1 não usa desc do seq=2" "flow_multi seq=1: assertConditionCommand"

flow_fixture "$TMP/runs-tri-focus-id" "2026-01-05_000000" "flow_focus_id" '[
 {"command":{"assertConditionCommand":{"condition":{"visible":{"idRegex":"order_focus_btn"}}}},"metadata":{"status":"FAILED","sequenceNumber":1,"error":{"message":"Element not found: id: order_focus_btn"}}}
]'
capture triage_env "$TMP/runs-tri-focus-id"
expect_rc "caso 7b: triage id contendo focus sai 0" 0
contains "caso 7b: dispara dica de Semantics" "semantics-index.sh"
not_contains "caso 7b: não dispara falso positivo de foco" "MAESTRO_WEB_POINTER_MOVE_MODE=fixed"

echo
if (( FAILED != 0 )); then
  echo "test-doctor-triage.sh FAILED"
  exit 1
fi
echo "test-doctor-triage.sh OK (7 casos offline)"
