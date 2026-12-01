#!/usr/bin/env bash
# Executa a suíte E2E completa (ou grupos específicos) em lotes com cenário isolado.
#
# Pré-requisito: db-up, api-start, proxy-start e web-start já no ar.
# Uso:
#   bash e2e-maestro/scripts/run-suite.sh                    # roda base + A..G + cnpj
#   bash e2e-maestro/scripts/run-suite.sh base A F           # roda apenas os grupos escolhidos
#   bash e2e-maestro/scripts/run-suite.sh --list             # lista grupos disponíveis
#
# Grupos disponíveis: base, A, B, C, D, E, F, G, cnpj
# (auth/sad_auth_setup exige web-start.sh --no-dev-key e continua rodando isolado).
set -uo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BASE_FLOWS=(
  smoke_customers.yaml
  edge_customer_legacy_empty.yaml
  sad_customer_register_validation.yaml
  happy_device_details.yaml
  regression_revision_entregue.yaml
  onda2_home_dashboard.yaml
  onda2_orders_list_search.yaml
  onda2_order_details_decision13.yaml
  onda2_customer_devices_and_duplicates.yaml
  onda2_new_service_order.yaml
  onda2_customer_notes.yaml
)

LOTE_A_FLOWS=(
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
  f24_closed_contacts.yaml
  f24_departure_fix_closed.yaml
  f24_dates_open_order.yaml
  f24_undo_close_restores_status.yaml
  f24_undo_close_disposed.yaml
  f24_undo_close_hidden_subsequent.yaml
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
)

CNPJ_FLOWS=(
  f25_customer_cnpj.yaml
)

if [[ "${1:-}" == "--list" ]]; then
  echo "Grupos: base A B C D E F G cnpj"
  exit 0
fi

if [[ $# -eq 0 ]]; then
  GROUPS=(base A B C D E F G cnpj)
else
  GROUPS=("$@")
fi

TOTAL_FAILS=0

run_fault() {
  local name="$1" mode="$2" scen="$3" flow="$4"
  echo "### FAULT $name — proxy=$mode — cenário=$scen"
  bash "$E2E_ROOT/scripts/proxy-mode.sh" pass >/dev/null
  bash "$E2E_ROOT/scripts/db-seed.sh" --reset || return 90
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
    G|g)
      local g_fails=0
      run_fault "boot_502" "502" "none" "faults/sad_proxy_502_boot.yaml" || g_fails=$((g_fails + 1))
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

for g in "${GROUPS[@]}"; do
  run_group "$g"
  rc=$?
  if [[ $rc -ne 0 ]]; then
    TOTAL_FAILS=$((TOTAL_FAILS + rc))
  fi
done

echo "=== RESUMO SUÍTE: grupos=(${GROUPS[*]}) falhas=$TOTAL_FAILS ==="
exit "$TOTAL_FAILS"
