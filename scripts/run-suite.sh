#!/usr/bin/env bash
# Executa a suíte E2E completa (ou grupos específicos) em lotes com cenário isolado.
#
# Pré-requisito: db-up, api-start, proxy-start e web-start já no ar.
# Uso:
#   bash e2e-maestro/scripts/run-suite.sh                    # roda base + A..G + cnpj + ocom (linha 4)
#   bash e2e-maestro/scripts/run-suite.sh base A F           # roda apenas os grupos escolhidos
#   bash e2e-maestro/scripts/run-suite.sh smoke              # sanidade rápida (5 flows); fora do default
#   bash e2e-maestro/scripts/run-suite.sh --list             # lista grupos disponíveis
#   bash e2e-maestro/scripts/run-suite.sh ocom               # operação comercial da OS (WORKS-17)
#   bash e2e-maestro/scripts/run-suite.sh --jobs 2           # suíte completa em 2 workers paralelos
#   bash e2e-maestro/scripts/run-suite.sh --jobs 3 A D F     # grupos escolhidos em até 3 workers
#   bash e2e-maestro/scripts/run-suite.sh --jobs 2 --ref feature/x A F  # API de todos na ref
#
# --ref <ref> (fallback: E2E_API_REF; a flag vence): garante a matriz inteira na mesma
# ref da API. Valida a ref antes de subir qualquer coisa; repassa `--ref` ao
# workers-up.sh (workers que este comando subir usam `api-start.sh --ref <ref>`); recusa
# (exit != 0, sem rodar flows) se o w1 ou um worker já de pé roda outra ref ou sem ref.
# O w1 nunca é subido/derrubado aqui: suba-o com `api-start.sh --ref <ref>`. Em --jobs 1
# confere a stack do ambiente atual.
# --front-ref <ref> (fallback: E2E_FRONT_REF): mesma semântica para o front
# (web-start.sh --ref). Em --jobs N>=2 o workers-up.sh também compara a versão do
# Flyway dos workers com a do w1 e aborta antes do primeiro flow se divergir.
#
# --jobs N (1..3, default 1 = comportamento sequencial de sempre):
#   - garante os workers 2..N no ar via workers-up.sh (stacks isoladas: DB/portas/.runs/w<k>);
#     workers que ESTE comando subiu são derrubados no EXIT, salvo E2E_KEEP_WORKERS=1
#     (ou --keep-workers). Workers que já estavam saudáveis nunca são derrubados;
#   - distribui os grupos (exceto G) entre os workers por peso estimado; `--jobs 2` na
#     suíte completa usa a divisão medida: w1=(A B cnpj) e w2=(F D E C base);
#   - G (faults do proxy) roda SEMPRE por último, isolado, no Worker 1;
#   - log por worker em .runs/suite-w<k>.log; resumo consolidado lê os grupos-*.tsv de
#     cada worker e o total de falhas (exit) soma as falhas de todos.
#
# Grupos disponíveis: base, A, B, C, D, E, F, G, cnpj, ocom, smoke
# `smoke` fica fora do default (SELECTED abaixo) de propósito: são flows já cobertos
# pelos lotes A/C/F/cnpj e rodá-lo junto duplicaria cada um deles.
# Os smokes onda2_* ficam fora do `base`: os lotes A–F cobrem o mesmo (U1–U5 do
# planos/anexos/ONDA2_MAPA_SLICES_E2E.md); continuam no config.yaml para rodar avulsos.
# (auth/sad_auth_setup exige web-start.sh --no-dev-key e continua rodando isolado).
set -uo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BASE_FLOWS=(
  smoke_customers.yaml
  edge_customer_legacy_empty.yaml
  sad_customer_register_validation.yaml
  onda2_customer_notes.yaml
)

LOTE_A_FLOWS=(
  f24_new_order_select_only.yaml
  f24_new_order_atomic.yaml
  f24_new_order_search_by_ap.yaml
  f24_new_order_search_by_os.yaml
  f24_new_order_search_by_customer.yaml
  f24_new_order_search_not_found.yaml
  f24_device_has_open_order.yaml
  f24_device_disposed.yaml
  f24_clone_device.yaml
  f24_new_order_revision_in_warranty.yaml
  f24_revision_expired_confirm.yaml
  f24_customer_register_secondary_phones.yaml
  f24_new_order_customer_secondary_phones.yaml
  f24_new_order_accessories.yaml
)

LOTE_B_FLOWS=(
  f24_revision_mark_with_payments_409.yaml
  f24_revision_no_payment.yaml
  f24_revision_unmark_keeps_origin.yaml
  f24_revision_mark_later_expired.yaml
)

LOTE_C_FLOWS=(
  f24_deliver_confirm_warranty.yaml
  f24_deliver_cancel.yaml
  f24_warranty_cleared_on_reject.yaml
  f24_warranty_restore_from_not_approved.yaml
  f24_warranty_edit_lock.yaml
  f24_device_warranty_last_delivered.yaml
)

LOTE_D_FLOWS=(
  f24_closed_order_readonly.yaml
  f24_new_order_from_delivered.yaml
  f24_closed_order_disposed.yaml
  f24_closed_payments.yaml
  f24_closed_payment_add.yaml
  f24_contact_to_delivered.yaml
  f24_closed_contacts.yaml
  f24_departure_fix_closed.yaml
  f24_dates_open_order.yaml
  f24_undo_close_restores_status.yaml
  f24_undo_close_disposed.yaml
  f24_undo_close_hidden_subsequent.yaml
  f24_order_accessories_edit.yaml
)

LOTE_E_FLOWS=(
  f24_device_open_order_and_disposed.yaml
  f24_duplicate_physical_device.yaml
  f24_edit_device_multi_orders.yaml
  f24_merge_customer_sheet.yaml
  f24_merge_overlap_409.yaml
  f24_duplicates_not_suggested.yaml
  f24_duplicates_skip.yaml
)

LOTE_F_FLOWS=(
  f24_dashboard_revision_card.yaml
  f24_orders_filters.yaml
  f24_orders_search_ap_os.yaml
  f24_orders_infinite_scroll.yaml
  f24_new_order_from_customer_detail.yaml
  f24_customers_list_badges.yaml
)

CNPJ_FLOWS=(
  f25_customer_cnpj.yaml
  f25_customer_gender_sheet.yaml
)

# Módulo operação comercial da OS (WORKS-17): alertas da Home, ciclo médio,
# atalhos wa.me/registro assistido e templates/notificações automáticas.
OCOM_FLOWS=(
  f26_home_alertas_operacionais.yaml
  f26_referencia_prazo_ciclo_medio.yaml
  f26_whatsapp_registro_assistido.yaml
  f26_templates_notificacoes.yaml
)

# Smoke de sanidade (T5.1): poucos flows de alta cobertura, agrupados por lote em
# `<cenario.sh>:<flow>` — cada flow exige o cenário do grupo onde ele já vive.
SMOKE_BATCHES=(
  "none:smoke_customers.yaml"
  "onda2_lote_a.sh:f24_new_order_atomic.yaml"
  "onda2_lote_c.sh:f24_deliver_confirm_warranty.yaml"
  "onda2_lote_f.sh:f24_orders_search_ap_os.yaml"
  "w2f2_cnpj.sh:f25_customer_cnpj.yaml"
)

if [[ "${1:-}" == "--list" ]]; then
  echo "Grupos: base A B C D E F G cnpj ocom smoke"
  echo "smoke: ${SMOKE_BATCHES[*]}"
  exit 0
fi

JOBS=1
KEEP_WORKERS="${E2E_KEEP_WORKERS:-0}"
API_REF="${E2E_API_REF:-}"
FRONT_REF="${E2E_FRONT_REF:-}"
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      echo "Grupos: base A B C D E F G cnpj ocom smoke"
      echo "smoke: ${SMOKE_BATCHES[*]}"
      exit 0
      ;;
    --jobs|-j)
      [[ $# -ge 2 ]] || { echo "--jobs exige um valor (1..3)." >&2; exit 2; }
      JOBS="$2"; shift 2 ;;
    --jobs=*) JOBS="${1#--jobs=}"; shift ;;
    --keep-workers) KEEP_WORKERS=1; shift ;;
    --ref)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      API_REF="$2"; shift 2 ;;
    --ref=*)
      API_REF="${1#--ref=}"
      [[ -n "$API_REF" ]] || { echo "--ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      shift ;;
    --front-ref)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--front-ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      FRONT_REF="$2"; shift 2 ;;
    --front-ref=*)
      FRONT_REF="${1#--front-ref=}"
      [[ -n "$FRONT_REF" ]] || { echo "--front-ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
if [[ ! "$JOBS" =~ ^[1-3]$ ]]; then
  echo "--jobs inválido: '$JOBS' (use 1, 2 ou 3)." >&2
  exit 2
fi

# Ref da API: falha cedo (ref inexistente ou stack de pé em outra ref), antes de subir
# qualquer worker ou rodar flows. Em --jobs 1 confere a stack do ambiente atual; em
# paralelo confere o w1 aqui e o workers-up.sh confere/sobe os demais.
REF_ARGS=()
[[ -n "$API_REF" ]] && REF_ARGS+=(--ref "$API_REF")
[[ -n "$FRONT_REF" ]] && REF_ARGS+=(--front-ref "$FRONT_REF")
if (( ${#REF_ARGS[@]} > 0 )); then
  if [[ "$JOBS" -eq 1 ]]; then
    bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" --verify-ref || {
      echo "[suite] ERRO: ${REF_ARGS[*]} recusado (veja acima); nenhum flow rodou." >&2
      exit 2
    }
  else
    bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" --verify-ref 1 || {
      echo "[suite] ERRO: ${REF_ARGS[*]} recusado (veja acima); nenhum worker subiu e nenhum flow rodou." >&2
      exit 2
    }
  fi
fi

# Não usar GROUPS: é variável especial do bash (grupos do usuário) e ignora atribuição.
if [[ ${#ARGS[@]} -eq 0 ]]; then
  SELECTED=(base A B C D E F cnpj ocom G)
else
  SELECTED=("${ARGS[@]}")
fi

TOTAL_FAILS=0

run_fault() {
  local name="$1" mode="$2" scen="$3" flow="$4" prepare="${5:-reset}"
  echo "### FAULT $name — proxy=$mode — cenário=$scen — banco=$prepare"
  bash "$E2E_ROOT/scripts/proxy-mode.sh" pass >/dev/null
  if [[ "$prepare" == "skip_reset" ]]; then
    # Fault que não toca no banco (ex.: 502 no boot): preserva a massa atual.
    echo "### FAULT $name — db-seed --reset pulado"
  else
    bash "$E2E_ROOT/scripts/db-seed.sh" --reset || return 90
  fi
  if [[ "$scen" != "none" ]]; then
    bash "$E2E_ROOT/db/scenarios/$scen" || return 91
  fi
  bash "$E2E_ROOT/scripts/proxy-mode.sh" "$mode"
  bash "$E2E_ROOT/scripts/run-flow.sh" "$E2E_ROOT/flows/$flow"
  local rc=$?
  bash "$E2E_ROOT/scripts/proxy-mode.sh" pass >/dev/null
  return $rc
}

run_group() {
  local g="$1"
  case "$g" in
    base) bash "$E2E_ROOT/scripts/run-flows.sh" base none "${BASE_FLOWS[@]}" ;;
    A|a)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_a onda2_lote_a.sh "${LOTE_A_FLOWS[@]}" ;;
    B|b)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_b onda2_lote_b.sh "${LOTE_B_FLOWS[@]}" ;;
    C|c)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_c onda2_lote_c.sh "${LOTE_C_FLOWS[@]}" ;;
    D|d)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_d onda2_lote_d.sh "${LOTE_D_FLOWS[@]}" ;;
    E|e)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_e onda2_lote_e.sh "${LOTE_E_FLOWS[@]}" ;;
    F|f)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_f onda2_lote_f.sh "${LOTE_F_FLOWS[@]}" ;;
    cnpj|CNPJ) bash "$E2E_ROOT/scripts/run-flows.sh" cnpj w2f2_cnpj.sh "${CNPJ_FLOWS[@]}" ;;
    ocom|OCOM) bash "$E2E_ROOT/scripts/run-flows.sh" ocom works17_operacao_comercial.sh "${OCOM_FLOWS[@]}" ;;
    smoke)
      local s_fails=0 batch scen flow
      for batch in "${SMOKE_BATCHES[@]}"; do
        scen="${batch%%:*}"; flow="${batch#*:}"
        bash "$E2E_ROOT/scripts/run-flows.sh" "smoke_${flow%.yaml}" "$scen" "$flow" \
          || s_fails=$((s_fails + 1))
      done
      return "$s_fails"
      ;;
    G|g)
      local g_fails=0
      run_fault "boot_502" "502" "none" "faults/sad_proxy_502_boot.yaml" "skip_reset" || g_fails=$((g_fails + 1))
      run_fault "R53_atomic_502" "502:POST:/v1/service-orders" "onda2_lote_a.sh" "faults/f24_new_order_atomic_502.yaml" || g_fails=$((g_fails + 1))
      run_fault "R54_merge_502" "502:POST:/merge" "onda2_lote_e.sh" "faults/f24_merge_502.yaml" || g_fails=$((g_fails + 1))
      return "$g_fails"
      ;;
    *)
      echo "Grupo desconhecido: $g (use --list)" >&2
      return 2
      ;;
  esac
}

run_sequential() {
  local g rc
  for g in "${SELECTED[@]}"; do
    run_group "$g"
    rc=$?
    if [[ $rc -ne 0 ]]; then
      TOTAL_FAILS=$((TOTAL_FAILS + rc))
    fi
    # Resultado por grupo para o orquestrador paralelo (--jobs N) consolidar sem
    # depender do exit code (limitado a 0..255).
    if [[ -n "${E2E_SUITE_RESULT_FILE:-}" ]]; then
      printf '%s\t%s\n' "$g" "$rc" >>"$E2E_SUITE_RESULT_FILE"
    fi
  done
}

if [[ "$JOBS" -eq 1 ]]; then
  run_sequential
  echo "=== RESUMO SUÍTE: grupos=(${SELECTED[*]}) falhas=$TOTAL_FAILS ==="
  exit "$TOTAL_FAILS"
fi

# ---------------------------------------------------------------------------
# Modo paralelo (--jobs N >= 2)
# ---------------------------------------------------------------------------

# Nome do grupos-<nome>.tsv gravado por run-flows.sh para cada grupo da suíte.
group_tsv_names() {
  local g
  case "$1" in
    base) echo base ;;
    A|a) echo lote_a ;;
    B|b) echo lote_b ;;
    C|c) echo lote_c ;;
    D|d) echo lote_d ;;
    E|e) echo lote_e ;;
    F|f) echo lote_f ;;
    cnpj|CNPJ) echo cnpj ;;
    ocom|OCOM) echo ocom ;;
    smoke)
      for g in "${SMOKE_BATCHES[@]}"; do g="${g#*:}"; echo "smoke_${g%.yaml}"; done ;;
  esac
}

# Peso estimado (tempo relativo medido na suíte); ordem decrescente:
# A, F, D, B, E, cnpj, C, base (smoke por último).
group_weight() {
  case "$1" in
    A|a) echo 80 ;;
    F|f) echo 70 ;;
    D|d) echo 60 ;;
    B|b) echo 50 ;;
    E|e) echo 40 ;;
    cnpj|CNPJ) echo 30 ;;
    ocom|OCOM) echo 45 ;;
    C|c) echo 20 ;;
    base) echo 10 ;;
    *) echo 5 ;;
  esac
}

RUN_G=0
PAR_GROUPS=()
for g in "${SELECTED[@]}"; do
  case "$g" in
    G|g) RUN_G=1 ;;
    *)
      if [[ -z "$(group_tsv_names "$g")" ]]; then
        echo "Grupo desconhecido: $g (use --list)" >&2
        exit 2
      fi
      PAR_GROUPS+=("$g") ;;
  esac
done

# Distribuição: W[k] = "g1 g2 ..." (índice 1..JOBS).
declare -a W=()
canon=$(printf '%s\n' "${PAR_GROUPS[@]}" | tr '[:lower:]' '[:upper:]' | sort | tr '\n' ' ')
if [[ "$JOBS" -eq 2 && "$canon" == "A B BASE C CNPJ D E F " ]]; then
  # Divisão medida para a suíte completa (tempo real equilibrado entre os dois workers).
  W[1]="A B cnpj"
  W[2]="F D E C base"
else
  # Round-robin por peso decrescente.
  mapfile -t SORTED < <(for g in "${PAR_GROUPS[@]}"; do printf '%s\t%s\n' "$(group_weight "$g")" "$g"; done | sort -t$'\t' -k1,1nr -s | cut -f2)
  i=0
  for g in "${SORTED[@]}"; do
    k=$(( i % JOBS + 1 ))
    W[k]="${W[k]:-}${W[k]:+ }$g"
    i=$((i + 1))
  done
fi
# Workers efetivos = os que receberam algum grupo (W[1] sempre existe se houver grupos).
ACTIVE=()
for ((k = 1; k <= JOBS; k++)); do
  [[ -n "${W[k]:-}" ]] && ACTIVE+=("$k")
done
NEED=${#ACTIVE[@]}

SUITE_START=$(date +%s)
STAMP=$(date +%Y%m%d-%H%M%S)
MAIN_RUNS="$E2E_ROOT/.runs"
mkdir -p "$MAIN_RUNS"

echo "=== SUÍTE PARALELA: jobs=$JOBS grupos=(${SELECTED[*]}) ==="
for k in "${ACTIVE[@]}"; do
  echo "    w$k: ${W[k]}"
done
[[ $RUN_G -eq 1 ]] && echo "    w1 (ao final, isolado): G"

# Workers 2..NEED: anota quais já estavam saudáveis antes de subir.
STARTED=()
if (( NEED >= 2 )); then
  for ((k = 2; k <= NEED; k++)); do
    bash "$E2E_ROOT/scripts/workers-up.sh" --check "$k" >/dev/null 2>&1 || STARTED+=("$k")
  done
fi

# Com --ref: workers já saudáveis em outra ref são recusados aqui, antes de o trap de
# cleanup existir (eles não foram subidos por este comando e não podem ser derrubados).
if (( ${#REF_ARGS[@]} > 0 && NEED >= 2 )); then
  for ((k = 2; k <= NEED; k++)); do
    [[ " ${STARTED[*]} " == *" $k "* ]] && continue
    bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" --verify-ref "$k" || {
      echo "[suite] ERRO: w$k já está de pé em outra ref; nada foi subido e nenhum flow rodou." >&2
      exit 2
    }
  done
fi

PIDS=()
cleanup() {
  local pid k
  for pid in "${PIDS[@]}"; do
    # Cada worker roda em sessão própria (setsid): mata o grupo inteiro (maestro/JVM).
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  if (( ${#STARTED[@]} > 0 )); then
    if [[ "$KEEP_WORKERS" == "1" ]]; then
      echo "[suite] workers mantidos no ar (E2E_KEEP_WORKERS=1): ${STARTED[*]}. Derrube com workers-down.sh."
    else
      for k in "${STARTED[@]}"; do
        bash "$E2E_ROOT/scripts/workers-down.sh" --only "$k" || true
      done
    fi
  fi
}
on_signal() {
  echo "[suite] interrompido; encerrando workers..." >&2
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM

if (( NEED >= 2 )); then
  bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" "$NEED" || {
    echo "[suite] ERRO: workers-up.sh $NEED falhou." >&2
    exit 1
  }
fi

# Dispara cada worker com o ambiente completo dele (tabela em workers-up.sh --env).
declare -A RESULT_FILE=() LOG_FILE=() RUNS_OF=()
for k in "${ACTIVE[@]}"; do
  env_lines="$(bash "$E2E_ROOT/scripts/workers-up.sh" --env "$k")"
  RUNS_OF[$k]="$(sed -n 's/^export E2E_RUNS_DIR=//p' <<<"$env_lines")"
  mkdir -p "${RUNS_OF[$k]}"
  RESULT_FILE[$k]="${RUNS_OF[$k]}/suite-result-$STAMP.tsv"
  LOG_FILE[$k]="$MAIN_RUNS/suite-w$k.log"
  : >"${RESULT_FILE[$k]}"
  # shellcheck disable=SC2086 # W[k] é uma lista de grupos separada por espaço
  (
    eval "$env_lines"
    export E2E_SUITE_RESULT_FILE="${RESULT_FILE[$k]}"
    # A ref já foi conferida/aplicada pelo orquestrador; o filho (--jobs 1) não reconfere.
    unset E2E_API_REF E2E_FRONT_REF
    exec setsid bash "$E2E_ROOT/scripts/run-suite.sh" --jobs 1 ${W[k]}
  ) >"${LOG_FILE[$k]}" 2>&1 &
  PIDS+=("$!")
  declare "WPID_$k=$!"
  echo "[suite] w$k iniciado (pid=$!, log=${LOG_FILE[$k]#"$E2E_ROOT"/})."
done

declare -A WRC=() WFAILS=() WWALL=()
for k in "${ACTIVE[@]}"; do
  pid_var="WPID_$k"
  wait "${!pid_var}"
  WRC[$k]=$?
  WWALL[$k]=$(( $(date +%s) - SUITE_START ))
  echo "[suite] w$k terminou (exit=${WRC[$k]}, ${WWALL[$k]}s)."
done
PIDS=()

# Soma as falhas por grupo gravadas por cada worker; se o worker não gravou nada
# (crash antes do 1º grupo), usa o exit code dele (mínimo 1 se ≠ 0).
FAILED_GROUPS=()
for k in "${ACTIVE[@]}"; do
  wf=0
  seen=0
  while IFS=$'\t' read -r g rc; do
    [[ -n "$g" ]] || continue
    seen=$((seen + 1))
    if [[ "$rc" -ne 0 ]]; then
      wf=$((wf + rc))
      FAILED_GROUPS+=("w$k:$g(rc=$rc)")
    fi
  done <"${RESULT_FILE[$k]}"
  expected=$(wc -w <<<"${W[k]}")
  if (( seen < expected )); then
    missing=$(( expected - seen ))
    echo "[suite] AVISO w$k: só $seen/$expected grupo(s) reportados (exit=${WRC[$k]}); contando $missing falha(s). Veja ${LOG_FILE[$k]}." >&2
    wf=$((wf + missing))
    FAILED_GROUPS+=("w$k:incompleto")
  fi
  WFAILS[$k]=$wf
  TOTAL_FAILS=$((TOTAL_FAILS + wf))
done

# G: faults do proxy, isolado no Worker 1 depois que todos os workers terminaram.
G_FAILS=0
if [[ $RUN_G -eq 1 ]]; then
  echo "=== G (faults) no Worker 1 — isolado ==="
  (
    eval "$(bash "$E2E_ROOT/scripts/workers-up.sh" --env 1)"
    run_group G
  )
  G_FAILS=$?
  if [[ $G_FAILS -ne 0 ]]; then
    TOTAL_FAILS=$((TOTAL_FAILS + G_FAILS))
    FAILED_GROUPS+=("w1:G(rc=$G_FAILS)")
  fi
fi

# Consolidação: lê os grupos-*.tsv de cada worker (só os gravados nesta execução) num
# TSV único worker/grupo/flow/status/duração.
CONSOLIDATED="$MAIN_RUNS/suite-jobs-$STAMP.tsv"
: >"$CONSOLIDATED"
FAILED_FLOWS=()
for k in "${ACTIVE[@]}"; do
  for g in ${W[k]}; do
    while read -r tsv_name; do
      tsv="${RUNS_OF[$k]}/grupos-$tsv_name.tsv"
      [[ -f "$tsv" ]] || continue
      (( $(stat -c %Y "$tsv") >= SUITE_START )) || continue
      while IFS=$'\t' read -r flow status dur; do
        [[ -n "$flow" ]] || continue
        printf 'w%s\t%s\t%s\t%s\t%s\n' "$k" "$g" "$flow" "$status" "$dur" >>"$CONSOLIDATED"
        [[ "$status" == "VERDE" ]] || FAILED_FLOWS+=("w$k/$g/$flow ($status, $dur)")
      done <"$tsv"
    done < <(group_tsv_names "$g")
  done
done

WALL=$(( $(date +%s) - SUITE_START ))
echo
echo "=== RESUMO SUÍTE PARALELA (jobs=$JOBS) ==="
for k in "${ACTIVE[@]}"; do
  printf '  w%s: grupos=(%s) falhas=%s exit=%s wall=%ss log=%s\n' \
    "$k" "${W[k]}" "${WFAILS[$k]}" "${WRC[$k]}" "${WWALL[$k]}" "${LOG_FILE[$k]#"$E2E_ROOT"/}"
done
[[ $RUN_G -eq 1 ]] && echo "  w1: grupos=(G) falhas=$G_FAILS (isolado, ao final)"
echo "  flows consolidados: $(wc -l <"$CONSOLIDATED") em ${CONSOLIDATED#"$E2E_ROOT"/}"
if (( ${#FAILED_FLOWS[@]} > 0 )); then
  echo "  flows com falha:"
  printf '    - %s\n' "${FAILED_FLOWS[@]}"
fi
if (( ${#FAILED_GROUPS[@]} > 0 )); then
  echo "  grupos com falha: ${FAILED_GROUPS[*]}"
fi
echo "=== RESUMO SUÍTE: grupos=(${SELECTED[*]}) jobs=$JOBS falhas=$TOTAL_FAILS wall=${WALL}s ==="
exit "$TOTAL_FAILS"
