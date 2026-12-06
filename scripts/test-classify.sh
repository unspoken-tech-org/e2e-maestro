#!/usr/bin/env bash
# Teste de classify_group (run-suite.sh) com TSVs sintéticos: KNOWN x NOVA, falha de
# seed/cenário, rc sem flow marcado e smoke com vários lotes. Roda no check-e2e.sh.
set -uo pipefail
# shellcheck disable=SC2317 # funções chamadas depois do source do run-suite.sh
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

{
  printf 'flow\tmotivo\tWORKS-id\texpira\n'
  printf 'flow_known.yaml\tquarentena de teste\tWORKS-1\t2999-12-31\n'
  printf 'flow_vencido\tvencida\tWORKS-1\t2000-01-01\n'
  printf ' f24_new_order_atomic \tcom espaços\tWORKS-1\t 2999-12-31 \n'
} >"$TMP/known.tsv"

export E2E_KNOWN_FAILURES_FILE="$TMP/known.tsv"
# shellcheck disable=SC1091,SC2317
RUN_SUITE_SOURCE_ONLY=1 source "$E2E_ROOT/scripts/run-suite.sh"

fails=0
check() { # <descrição> <esperado> <obtido>
  if [[ "$2" == "$3" ]]; then echo "ok   $1 ($3)"; else echo "FAIL $1: esperado '$2', obtido '$3'"; fails=$((fails + 1)); fi
}
tsv() { local f="$TMP/$1/grupos-$2.tsv"; mkdir -p "$TMP/$1"; shift 2; : >"$f"; local l; for l in "$@"; do printf '%b\n' "$l" >>"$f"; done; }

# 1) KNOWN sozinho: não conta como NOVA.
tsv c1 base 'flow_known\tVERMELHO\t3s' 'outro\tVERDE\t2s'
check "KNOWN sozinho" "0 1" "$(classify_group base 1 "$TMP/c1" 2>/dev/null)"
# 2) Falha nova + KNOWN no mesmo lote.
tsv c2 base 'flow_known\tVERMELHO\t3s' 'quebrou\tVERMELHO\t2s'
check "NOVA + KNOWN" "1 1" "$(classify_group base 2 "$TMP/c2" 2>/dev/null)"
# 3) Entrada vencida não vale: falha vira NOVA.
tsv c3 base 'flow_vencido\tVERMELHO\t3s'
check "quarentena vencida" "1 0" "$(classify_group base 1 "$TMP/c3" 2>/dev/null)"
# 4) Seed falhou (TSV com o marcador do run-flows.sh): 1 NOVA, não 90.
tsv c4 base 'SEED_FAIL\tVERMELHO\t-'
check "seed com marcador" "1 0" "$(classify_group base 90 "$TMP/c4" 2>/dev/null)"
# 5) rc de seed/cenário sem TSV nenhum (crash antes de gravar): 1 NOVA.
mkdir -p "$TMP/c5"
check "rc 91 sem TSV" "1 0" "$(classify_group base 91 "$TMP/c5" 2>/dev/null)"
# 6) rc sem flow marcado (G, sem TSV): conta o rc.
check "G rc=2 sem TSV" "2 0" "$(classify_group G 2 "$TMP/c5" 2>/dev/null)"
# 7) smoke: um lote com seed vazio (marcador) + outro com só KNOWN -> NOVA continua 1.
mkdir -p "$TMP/c7"
for name in $(group_tsv_names smoke); do : >"$TMP/c7/grupos-$name.tsv"; done
first="$(group_tsv_names smoke | sed -n 1p)"; second="$(group_tsv_names smoke | sed -n 2p)"
printf 'SEED_FAIL\tVERMELHO\t-\n' >"$TMP/c7/grupos-$first.tsv"
printf 'f24_new_order_atomic\tVERMELHO\t9s\n' >"$TMP/c7/grupos-$second.tsv"
check "smoke seed + KNOWN (espaços trimados)" "1 1" "$(classify_group smoke 2 "$TMP/c7" 2>/dev/null)"
# 8) smoke: lote com seed vazio SEM marcador (TSV antigo) + KNOWN -> excedente rc-bad vira NOVA.
printf '' >"$TMP/c7/grupos-$first.tsv"
check "smoke rc>bad sem marcador" "1 1" "$(classify_group smoke 2 "$TMP/c7" 2>/dev/null)"
# 9) KNOWN que passou: aviso de quarentena e classe OK_KNOWN.
tsv c9 base 'flow_known\tVERDE\t3s'
out="$(classify_group base 0 "$TMP/c9" "$TMP/c9/out.tsv" 2>&1 >/dev/null)"
check "aviso KNOWN passou" "[quarentena] flow_known passou: remova de known-failures.tsv" "$out"
check "classe OK_KNOWN" "OK_KNOWN" "$(cut -f4 "$TMP/c9/out.tsv")"
# 10) Exit limitado a 255.
# shellcheck disable=SC2034 # lido por suite_exit
check "exit limitado" "255" "$( (TOTAL_FAILS=300; suite_exit); echo $?)"

if (( fails > 0 )); then echo "test-classify.sh: $fails falha(s)"; exit 1; fi
echo "test-classify.sh: OK"
