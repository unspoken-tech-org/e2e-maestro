#!/usr/bin/env bash
# Testes do lint de flows (check-e2e.sh, checks 4d) com flows sintéticos em diretório
# temporário: um caso ruim (FAIL) e ao menos um bom (OK) por regra, além da validação da
# allowlist legada. Roda no próprio check-e2e.sh (check 4e) e standalone.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LINT="$SCRIPT_DIR/check-e2e.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0

# mk <caso> <flow-relativo>: cria flows/<flow> com front matter + YAML lido do stdin.
mk() {
  local dir="$TMP/$1" rel="$2"
  mkdir -p "$dir/flows/$(dirname "$rel")"
  [[ -f "$dir/allow.tsv" ]] || printf 'rule\tflow\tmatch\tmotivo\tWORKS-id\texpira\n' >"$dir/allow.tsv"
  { printf 'url: http://localhost:3000\n---\n'; cat; } >"$dir/flows/$rel"
}

# allow <caso> <rule> <flow> <match> [motivo] [works] [expira]
allow() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$2" "$3" "$4" "${5:-motivo de teste}" "${6:-WORKS-61}" "${7:-2999-12-31}" >>"$TMP/$1/allow.tsv"
}

# expect <descrição> <rc-esperado> <trecho-esperado> <trecho-proibido> <caso>
expect() {
  local desc="$1" want_rc="$2" want="$3" forbid="$4" dir="$TMP/$5" out rc
  out="$(bash "$LINT" --lint-only --flows-dir "$dir/flows" --allowlist "$dir/allow.tsv" 2>&1)"
  rc=$?
  local ok=1
  (( rc == want_rc )) || ok=0
  if [[ -n "$want" ]] && ! grep -qF -- "$want" <<<"$out"; then ok=0; fi
  if [[ -n "$forbid" ]] && grep -qF -- "$forbid" <<<"$out"; then ok=0; fi
  if (( ok )); then
    echo "ok   $desc"
  else
    echo "FAIL $desc: esperado rc=$want_rc${want:+ + '$want'}${forbid:+ sem '$forbid'}, obtido rc=$rc"
    printf '%s\n' "$out" | sed 's/^/     | /'
    fails=$((fails + 1))
  fi
}

# 1) Diretório vazio: sem flow nenhum é falha (o lint não pode passar em silêncio).
mkdir -p "$TMP/vazio/flows"
printf 'rule\tflow\tmatch\tmotivo\tWORKS-id\texpira\n' >"$TMP/vazio/allow.tsv"
expect "sem flows" 1 "nenhum flow YAML" "" vazio

# 2) waitForAnimationToEnd: FAIL por padrão, OK na allowlist, OK quando é extendedWaitUntil.
mk wait novo.yaml <<'Y'
- waitForAnimationToEnd:
    timeout: 3000
- assertVisible:
    id: "home.stats"
Y
expect "waitForAnimationToEnd reprova" 1 "FAIL: wait-animation: flows/novo.yaml:3" "" wait
allow wait wait-animation novo.yaml waitForAnimationToEnd
expect "waitForAnimationToEnd na allowlist" 0 "OK: lint de flows" "FAIL:" wait

mk wait-ok novo.yaml <<'Y'
- extendedWaitUntil:
    visible:
      id: "home.stats"
    timeout: 5000
Y
expect "extendedWaitUntil no lugar do waitForAnimationToEnd" 0 "OK: lint de flows" "FAIL:" wait-ok

# 3) Teto de timeout: 20000 reprova; 15000 passa; 30000 só nos flows de boot/fault/auth.
mk timeout novo.yaml <<'Y'
- extendedWaitUntil:
    visible:
      id: "customersList.searchField"
    timeout: 20000
Y
expect "extendedWaitUntil 20000 reprova" 1 "FAIL: extended-timeout: flows/novo.yaml:6" "" timeout

mk timeout-ok novo.yaml <<'Y'
- extendedWaitUntil:
    visible:
      id: "customersList.searchField"
    timeout: 15000
Y
expect "extendedWaitUntil 15000 passa" 0 "OK: lint de flows" "FAIL:" timeout-ok

mk timeout-boot subflows/boot_home.yaml <<'Y'
- launchApp
- extendedWaitUntil:
    visible:
      id: "drawer.customers"
    timeout: 30000
Y
expect "30000 permitido em subflows/boot_home" 0 "OK: lint de flows" "FAIL:" timeout-boot

mk timeout-boot-alto subflows/boot_home.yaml <<'Y'
- launchApp
- extendedWaitUntil:
    visible:
      id: "drawer.customers"
    timeout: 40000
Y
expect "boot_home acima da exceção (40000) reprova" 1 "timeout: 40000 > teto 30000" "" timeout-boot-alto

# 4) Recargas efetivas (launchApp/boot_home, inclusive via subflow): >=2 sem
# '# PERSISTENCE_RELOAD:' reprova; navegação sem relançar o app (nav/open_customers) não conta.
printf -- '- launchApp\n' | mk reload subflows/boot_home.yaml
mk reload novo.yaml <<'Y'
- runFlow: subflows/boot_home.yaml
- tapOn:
    id: "drawer.customers"
- runFlow: subflows/boot_home.yaml
Y
expect "2 recargas sem comentário reprovam" 1 "FAIL: reload-multi: flows/novo.yaml:6" "" reload

printf -- '- launchApp\n' | mk reload-ok subflows/boot_home.yaml
mk reload-ok novo.yaml <<'Y'
# PERSISTENCE_RELOAD: reabre o app para checar o auto-login com a DEV_API_KEY
- runFlow: subflows/boot_home.yaml
- tapOn:
    id: "drawer.customers"
# PERSISTENCE_RELOAD: valida que a OS sobrevive ao reload da Home
- runFlow: subflows/boot_home.yaml
Y
expect "2 recargas justificadas passam" 0 "OK: lint de flows" "FAIL:" reload-ok

printf -- '- launchApp\n' | mk reload-parcial subflows/boot_home.yaml
mk reload-parcial novo.yaml <<'Y'
# PERSISTENCE_RELOAD: reabre o app para checar o auto-login com a DEV_API_KEY
- runFlow: subflows/boot_home.yaml
- tapOn:
    id: "drawer.customers"
- runFlow: subflows/boot_home.yaml
Y
expect "recarga sem justificativa própria reprova" 1 "FAIL: reload-multi: flows/novo.yaml:7" "" reload-parcial

printf -- '- launchApp\n' | mk reload-unico subflows/boot_home.yaml
mk reload-unico novo.yaml <<'Y'
- runFlow: subflows/boot_home.yaml
- assertVisible:
    id: "drawer.customers"
Y
expect "1 recarga passa" 0 "OK: lint de flows" "FAIL:" reload-unico

printf -- '- tapOn:\n    id: "drawer.customers"\n' | mk reload-nav subflows/open_customers.yaml
printf -- '- launchApp\n' | mk reload-nav subflows/boot_home.yaml
mk reload-nav novo.yaml <<'Y'
- runFlow: subflows/boot_home.yaml
- runFlow: subflows/open_customers.yaml
Y
expect "boot + navegação sem relançar não conta" 0 "OK: lint de flows" "FAIL:" reload-nav

printf -- '- runFlow: boot_home.yaml\n' | mk reload-transitivo subflows/open_order.yaml
printf -- '- launchApp\n' | mk reload-transitivo subflows/boot_home.yaml
mk reload-transitivo novo.yaml <<'Y'
- runFlow: subflows/boot_home.yaml
- runFlow: subflows/open_order.yaml
Y
expect "2º boot via subflow aninhado reprova" 1 "FAIL: reload-multi: flows/novo.yaml:4" "" reload-transitivo

# 5) tapOn sem id: texto livre reprova; id passa; rótulo nativo do Material passa.
mk tap novo.yaml <<'Y'
- tapOn:
    text: "Ver detalhes"
Y
expect "tapOn por texto reprova" 1 'FAIL: tap-on-no-id: flows/novo.yaml:3 tapOn sem id: "Ver detalhes"' "" tap

mk tap-id novo.yaml <<'Y'
- tapOn:
    id: "customersList.card.1"
Y
expect "tapOn com id passa" 0 "OK: lint de flows" "FAIL:" tap-id

mk tap-nativo novo.yaml <<'Y'
- tapOn: "OK"
- tapOn:
    text: "Salvar data"
- tapOn: "${PICK_VALID_LABEL}"
Y
expect "rótulos nativos do Material passam" 0 "OK: lint de flows" "FAIL:" tap-nativo

mk tap-allow novo.yaml <<'Y'
- tapOn: ".*11988880003.*"
Y
allow tap-allow tap-on-no-id novo.yaml 'tapOn:.*11988880003.*'
expect "tapOn por texto na allowlist passa" 0 "OK: lint de flows" "FAIL:" tap-allow

# 6) assertNotVisible: >2 gera WARN (não falha) e '# BUSINESS_RULE:' dispensa o aviso.
mk not-visible novo.yaml <<'Y'
- assertNotVisible: ".*Erro.*"
- assertNotVisible: ".*Falha.*"
- assertNotVisible: ".*Indisponível.*"
Y
expect "3 assertNotVisible viram WARN" 0 "WARN: assert-not-visible: 1 flow(s) legado(s): flows/novo.yaml(3)" "" not-visible

mk not-visible-ok novo.yaml <<'Y'
# BUSINESS_RULE: a lista vazia precisa provar as três ausências de estado
- assertNotVisible: ".*Erro.*"
- assertNotVisible: ".*Falha.*"
- assertNotVisible: ".*Indisponível.*"
Y
expect "# BUSINESS_RULE: dispensa o WARN" 0 "OK: lint de flows" "assert-not-visible" not-visible-ok

# 7) Orçamento de comandos: 51 reprova, 50 passa, allowlist legada cobre flow existente.
{ for i in $(seq 1 51); do printf -- '- assertVisible:\n    id: "passo.%s"\n' "$i"; done; } | mk size grande.yaml
expect "51 comandos reprovam" 1 "FAIL: flow-size: flows/grande.yaml" "" size
allow size flow-size grande.yaml size
expect "flow acima do teto na allowlist" 0 "OK: lint de flows" "FAIL:" size

{ for i in $(seq 1 50); do printf -- '- assertVisible:\n    id: "passo.%s"\n' "$i"; done; } | mk size-ok limite.yaml
expect "50 comandos passam" 0 "OK: lint de flows" "FAIL:" size-ok

# 8) retry: reprova no flow comum, passa nos dois subflows onde é conhecido.
mk retry novo.yaml <<'Y'
- retry:
    maxRetries: 2
    commands:
      - tapOn:
          id: "newOrder.newDeviceModel"
Y
expect "retry em flow comum reprova" 1 "FAIL: retry-block: flows/novo.yaml:3" "" retry

mk retry-ok subflows/open_customer_detail.yaml <<'Y'
- retry:
    maxRetries: 2
    commands:
      - tapOn:
          id: "customersList.card.1"
Y
expect "retry em subflows/open_customer_detail passa" 0 "OK: lint de flows" "FAIL:" retry-ok

mk retry-ok2 subflows/nav_customer_detail.yaml <<'Y'
- retry:
    maxRetries: 2
    commands:
      - tapOn:
          id: "customersList.card.1"
Y
expect "retry em subflows/nav_customer_detail passa" 0 "OK: lint de flows" "FAIL:" retry-ok2

# 9) Cascata de assertVisible: 4 seguidos viram WARN; 3 com ação no meio, não.
mk cascade novo.yaml <<'Y'
- assertVisible:
    id: "a"
- assertVisible:
    id: "b"
- assertVisible:
    id: "c"
- assertVisible:
    id: "d"
Y
expect "4 assertVisible seguidos viram WARN" 0 "WARN: assert-visible-cascade: 1 flow(s) legado(s): flows/novo.yaml" "" cascade

mk cascade-ok novo.yaml <<'Y'
- assertVisible:
    id: "a"
- assertVisible:
    id: "b"
- tapOn:
    id: "aba.contatos"
- assertVisible:
    id: "c"
- assertVisible:
    id: "d"
Y
expect "3 assertVisible entre ações não avisam" 0 "OK: lint de flows" "assert-visible-cascade" cascade-ok

# 10) scroll/swipe cego reprova (com e sem ':'); scrollUntilVisible passa.
mk scroll novo.yaml <<'Y'
- scroll:
    direction: DOWN
- swipe:
    direction: UP
- scroll
Y
expect "scroll cego reprova" 1 "FAIL: blind-scroll: flows/novo.yaml:3 scroll" "" scroll
expect "swipe cego reprova" 1 "FAIL: blind-scroll: flows/novo.yaml:5 swipe" "" scroll
expect "scroll sem ':' reprova" 1 "FAIL: blind-scroll: flows/novo.yaml:7 scroll" "" scroll

mk scroll-ok novo.yaml <<'Y'
- scrollUntilVisible:
    element:
      id: "orderDetails.tab.contacts"
    direction: DOWN
    timeout: 10000
Y
expect "scrollUntilVisible passa" 0 "OK: lint de flows" "FAIL:" scroll-ok

# 11) Allowlist: entrada obsoleta, vencida, WORKS-id inválido, flow inexistente, WARN, cabeçalho.
mk stale novo.yaml <<'Y'
- extendedWaitUntil:
    visible:
      id: "home.stats"
    timeout: 5000
Y
allow stale extended-timeout novo.yaml timeout:20000
expect "entrada obsoleta reprova" 1 "entrada obsoleta (extended-timeout, novo.yaml, timeout:20000)" "" stale

mk vencida novo.yaml <<'Y'
- waitForAnimationToEnd
Y
allow vencida wait-animation novo.yaml waitForAnimationToEnd "motivo" "WORKS-61" "2000-01-01"
expect "entrada vencida reprova" 1 "entrada vencida em 2000-01-01" "" vencida

mk works novo.yaml <<'Y'
- waitForAnimationToEnd
Y
allow works wait-animation novo.yaml waitForAnimationToEnd "motivo" "61"
expect "WORKS-id inválido reprova" 1 "WORKS-id ausente/inválido '61'" "" works

mk sem-flow novo.yaml <<'Y'
- waitForAnimationToEnd
Y
allow sem-flow wait-animation nao-existe.yaml waitForAnimationToEnd
expect "flow inexistente na allowlist reprova" 1 "flow inexistente 'nao-existe.yaml'" "" sem-flow

mk warn-rule novo.yaml <<'Y'
- waitForAnimationToEnd
Y
allow warn-rule assert-not-visible novo.yaml '*'
expect "regra WARN na allowlist reprova" 1 "é WARN e não entra na allowlist" "" warn-rule

mk header novo.yaml <<'Y'
- waitForAnimationToEnd
Y
printf 'rule\tflow\tmatch\n' >"$TMP/header/allow.tsv"
expect "cabeçalho inválido reprova" 1 "cabeçalho deve ser" "" header

# 12) Guardrail de flows órfãos (check-e2e.sh --orphans-only --suite-script): todo *.yaml
# de flows/ precisa estar registrado no run-suite.sh; config/subflows/auth/standalone são
# exceções explícitas. Fixture sintética com flows/ + run-suite.sh próprios.
orphans_fixture() {
  local dir="$TMP/$1"
  mkdir -p "$dir/flows/subflows" "$dir/flows/auth" "$dir/flows/faults"
  printf 'url: http://localhost:3000\n---\n- launchApp\n' >"$dir/flows/config.yaml"
  printf -- '- launchApp\n' >"$dir/flows/subflows/boot_home.yaml"
  printf -- '- launchApp\n' >"$dir/flows/auth/sad_auth_setup.yaml"
  printf -- '- launchApp\n' >"$dir/flows/base_flow.yaml"
  printf -- '- launchApp\n' >"$dir/flows/faults/known_502.yaml"
  # Os 5 smokes onda2_* legados: rodam avulsos e vivem na lista STANDALONE_FLOWS do check.
  printf -- '- launchApp\n' >"$dir/flows/onda2_customer_devices_and_duplicates.yaml"
  printf -- '- launchApp\n' >"$dir/flows/onda2_home_dashboard.yaml"
  printf -- '- launchApp\n' >"$dir/flows/onda2_new_service_order.yaml"
  printf -- '- launchApp\n' >"$dir/flows/onda2_order_details_decision13.yaml"
  printf -- '- launchApp\n' >"$dir/flows/onda2_orders_list_search.yaml"
  cat >"$dir/run-suite.sh" <<'SH'
BASE_FLOWS=(
  base_flow.yaml   # comentário no fim da linha não invalida o registro
)
run_fault "boot_502" "502" "none" "faults/known_502.yaml" "skip_reset" || true
SH
}

# expect_orphans <descrição> <rc-esperado> <trecho-esperado> <trecho-proibido> <caso>
expect_orphans() {
  local desc="$1" want_rc="$2" want="$3" forbid="$4" dir="$TMP/$5" out rc
  out="$(bash "$LINT" --orphans-only --flows-dir "$dir/flows" --suite-script "$dir/run-suite.sh" 2>&1)"
  rc=$?
  local ok=1
  (( rc == want_rc )) || ok=0
  if [[ -n "$want" ]] && ! grep -qF -- "$want" <<<"$out"; then ok=0; fi
  if [[ -n "$forbid" ]] && grep -qF -- "$forbid" <<<"$out"; then ok=0; fi
  if (( ok )); then
    echo "ok   $desc"
  else
    echo "FAIL $desc: esperado rc=$want_rc${want:+ + '$want'}${forbid:+ sem '$forbid'}, obtido rc=$rc"
    printf '%s\n' "$out" | sed 's/^/     | /'
    fails=$((fails + 1))
  fi
}

# 12a) Fixture totalmente registrada (array + run_fault) passa; config/subflows/auth e os
# 5 standalones legados não contam como órfãos.
orphans_fixture orf-ok
expect_orphans "flows todos registrados passam" 0 "OK: guardrail de flows órfãos" "FAIL:" orf-ok

# 12b) Flow de raiz novo e não registrado reprova citando o caminho relativo.
orphans_fixture orf-raiz
printf -- '- launchApp\n' >"$TMP/orf-raiz/flows/f99_orphan.yaml"
expect_orphans "flow de raiz órfão reprova" 1 "f99_orphan.yaml" "OK:" orf-raiz
expect_orphans "mensagem orienta o run-suite.sh" 1 "registre cada flow acima em um grupo de scripts/run-suite.sh" "" orf-raiz

# 12c) Fault novo fora do run_fault reprova (faults/*.yaml NÃO é exceção).
orphans_fixture orf-fault
printf -- '- launchApp\n' >"$TMP/orf-fault/flows/faults/orphan_502.yaml"
expect_orphans "fault órfão reprova" 1 "faults/orphan_502.yaml" "OK:" orf-fault

# 12d) Registro comentado não vale: o flow continua órfão.
orphans_fixture orf-comentado
printf -- '- launchApp\n' >"$TMP/orf-comentado/flows/f28_bar.yaml"
printf '# f28_bar.yaml\n' >>"$TMP/orf-comentado/run-suite.sh"
expect_orphans "registro só em comentário reprova" 1 "f28_bar.yaml" "OK:" orf-comentado

if (( fails > 0 )); then
  echo "test-check-e2e.sh: $fails falha(s)"
  exit 1
fi
echo "test-check-e2e.sh: OK"
