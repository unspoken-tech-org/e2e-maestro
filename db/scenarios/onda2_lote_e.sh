#!/usr/bin/env bash
# Massa do lote E (Ficha do cliente, aparelho e duplicados) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-reset.sh && db-seed.sh` com a API da onda no ar.
# Ids vão para $RUNS_DIR/scenario-lote_e.env:
#   Renata Lote E  -> aparelho com OS aberta (R42: não selecionável na Nova OS, link "Ver OS")
#                     + aparelho DESCARTADO (R42: selo "Descartado", não selecionável na Nova OS)
#   Sofia Lote E   -> aparelho sem OS (R43: "Novo aparelho igual" encadeia para "+ Nova OS")
#   Tatiane Lote E -> 2 aparelhos iguais sem sobreposição; destino sem etiqueta/S/N/obs e
#                     origem com etiqueta/S/N/obs (R45: unificar preserva as 2 OS e copia campos)
#   Ursula Lote E  -> 2 aparelhos iguais com passagens sobrepostas (R46: não sugeridos; merge 409)
#   Vera Lote E    -> 2 aparelhos iguais com etiquetas diferentes (R47: par não sugerido)
#   William Lote E -> 2 aparelhos iguais sem etiqueta, passagens sem sobreposição (R48: pular)
#   Xavier Lote E  -> 1 aparelho com 2 OS (R44: aviso no "Editar aparelho")
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
# Snapshot do estado final do cenário (cache em ~/.cache/workshop-e2e-stack/db-snapshots):
# com a mesma massa/migrations/dia, restaura o dump em 1 psql em vez das dezenas de
# chamadas HTTP abaixo. Opt-out: E2E_DB_SNAPSHOT=0.
source "$S/db-snapshot.sh"
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
sql() { bash "$S/sql.sh" "$@" >/dev/null; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-lote_e.env"

# R46 (API) — merge de passagens sobrepostas deve responder 409 merge-overlapping-orders.
# Roda nos dois caminhos (massa completa e snapshot restaurado): é a única verificação
# do cenário que exercita a API e não só o estado do banco.
r46_api_409() {
  local code error
  code=$(curl -s -o "$RUNS_DIR/scenario-api-body" -w '%{http_code}' -X POST \
    "http://127.0.0.1:${E2E_API_PORT}/v1/customer-devices/$1/merge" \
    -H "Authorization: Bearer $(cat "$RUNS_DIR/scenario-api-token")" -H 'Content-Type: application/json' \
    -d "{\"sourceIds\":[$2]}")
  error=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("code",""))' "$RUNS_DIR/scenario-api-body")
  if [[ "$code" != "409" || "$error" != *"merge-overlapping-orders"* ]]; then
    echo "[lote E] R46: esperado 409 merge-overlapping-orders, recebido HTTP $code ($error)" >&2
    return 1
  fi
  return 0
}

rc=0
db_snapshot_try_restore lote_e "${BASH_SOURCE[0]}" "$out" || rc=$?
if [[ "$rc" == "0" ]]; then
  # ids vêm do .env restaurado; a checagem da API roda de novo com o token novo.
  # shellcheck disable=SC1090
  source "$out"
  r46_api_409 "$URSULA_DEVICE_A" "$URSULA_DEVICE_B" || exit 1
  cat "$out"
  exit 0
fi
if [[ "$rc" != "1" ]]; then
  echo "[lote E] ERRO: snapshot restaurado mas sem token da API; verifique a API." >&2
  exit 1
fi

: >"$out"

customer() { # nome telefone
  local cpf
  cpf=$(bash "$S/cpfgen.sh")
  api POST /v1/customer "{\"name\":\"$1\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$2\",\"isPrimary\":true}]}" | jget 'd["customerId"]'
}

new_device() { # customerId modelo label serial notes
  api POST /v1/customer-devices "{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Samsung\",\"model\":\"$2\"},\"colors\":[\"Preto\"],\"label\":$3,\"serialNumber\":$4,\"physicalNotes\":$5}" | jget 'd["id"]'
}

order_new_device() { # customerId modelo label serial notes
  api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Samsung\",\"model\":\"$2\"},\"colors\":[\"Preto\"],\"label\":$3,\"serialNumber\":$4,\"physicalNotes\":$5},\"problem\":\"Nao liga\",\"warrantyDays\":90}"
}

order_existing_device() { # deviceId problema
  api POST /v1/service-orders "{\"customerDeviceId\":$1,\"problem\":\"$2\",\"warrantyDays\":90}"
}

status() { api PATCH "/v1/service-orders/$1/status" "{\"status\":\"$2\"}" >/dev/null; }

order_parts() { # json
  ORDER_ID=$(jget 'd["id"]' <<<"$1")
  DEVICE_ID=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$1")
}

# R42 — Renata: aparelho na oficina + aparelho descartado
RENATA_CUSTOMER=$(customer "Renata Lote E" 11999990001)
order_parts "$(order_new_device "$RENATA_CUSTOMER" "Galaxy A10" null null null)"
RENATA_OPEN_ORDER=$ORDER_ID
RENATA_OPEN_DEVICE=$DEVICE_ID
status "$RENATA_OPEN_ORDER" EM_ANDAMENTO
order_parts "$(order_new_device "$RENATA_CUSTOMER" "Galaxy A20" null null null)"
RENATA_DISPOSED_ORDER=$ORDER_ID
RENATA_DISPOSED_DEVICE=$DEVICE_ID
status "$RENATA_DISPOSED_ORDER" PRONTO
status "$RENATA_DISPOSED_ORDER" DESCARTADO
printf 'RENATA_CUSTOMER=%s\nRENATA_OPEN_DEVICE=%s\nRENATA_OPEN_ORDER=%s\nRENATA_DISPOSED_DEVICE=%s\nRENATA_DISPOSED_ORDER=%s\n' \
  "$RENATA_CUSTOMER" "$RENATA_OPEN_DEVICE" "$RENATA_OPEN_ORDER" "$RENATA_DISPOSED_DEVICE" "$RENATA_DISPOSED_ORDER" >>"$out"

# R43 — Sofia: aparelho sem OS para "Novo aparelho igual"
SOFIA_CUSTOMER=$(customer "Sofia Lote E" 11999990002)
SOFIA_DEVICE=$(new_device "$SOFIA_CUSTOMER" "Galaxy A30" null null null)
printf 'SOFIA_CUSTOMER=%s\nSOFIA_DEVICE=%s\n' "$SOFIA_CUSTOMER" "$SOFIA_DEVICE" >>"$out"

# R45 — Tatiane: 2 aparelhos iguais, passagens sem sobreposição; origem com campos preenchidos
TATIANE_CUSTOMER=$(customer "Tatiane Lote E" 11999990003)
order_parts "$(order_new_device "$TATIANE_CUSTOMER" "Galaxy A40" null null null)"
TATIANE_TARGET_ORDER=$ORDER_ID
TATIANE_TARGET_DEVICE=$DEVICE_ID
status "$TATIANE_TARGET_ORDER" ENTREGUE
sql "update service_orders set entry_date = now() - interval '65 days', departure_date = now() - interval '60 days', closed_at = now() - interval '60 days' where id = $TATIANE_TARGET_ORDER"
order_parts "$(order_new_device "$TATIANE_CUSTOMER" "Galaxy A40" '"Fita azul"' '"SN-E2E-45"' '"Risco na lateral"')"
TATIANE_SOURCE_ORDER=$ORDER_ID
TATIANE_SOURCE_DEVICE=$DEVICE_ID
status "$TATIANE_SOURCE_ORDER" ENTREGUE
sql "update service_orders set entry_date = now() - interval '15 days', departure_date = now() - interval '10 days', closed_at = now() - interval '10 days' where id = $TATIANE_SOURCE_ORDER"
printf 'TATIANE_CUSTOMER=%s\nTATIANE_TARGET_DEVICE=%s\nTATIANE_TARGET_ORDER=%s\nTATIANE_SOURCE_DEVICE=%s\nTATIANE_SOURCE_ORDER=%s\n' \
  "$TATIANE_CUSTOMER" "$TATIANE_TARGET_DEVICE" "$TATIANE_TARGET_ORDER" "$TATIANE_SOURCE_DEVICE" "$TATIANE_SOURCE_ORDER" >>"$out"

# R46 — Ursula: 2 aparelhos iguais com passagens abertas sobrepostas
URSULA_CUSTOMER=$(customer "Ursula Lote E" 11999990004)
order_parts "$(order_new_device "$URSULA_CUSTOMER" "Galaxy A50" null null null)"
URSULA_DEVICE_A=$DEVICE_ID
URSULA_ORDER_A=$ORDER_ID
status "$URSULA_ORDER_A" EM_ANDAMENTO
sql "update service_orders set entry_date = now() - interval '10 days' where id = $URSULA_ORDER_A"
order_parts "$(order_new_device "$URSULA_CUSTOMER" "Galaxy A50" null null null)"
URSULA_DEVICE_B=$DEVICE_ID
URSULA_ORDER_B=$ORDER_ID
status "$URSULA_ORDER_B" EM_ANDAMENTO
sql "update service_orders set entry_date = now() - interval '5 days' where id = $URSULA_ORDER_B"
printf 'URSULA_CUSTOMER=%s\nURSULA_DEVICE_A=%s\nURSULA_ORDER_A=%s\nURSULA_DEVICE_B=%s\nURSULA_ORDER_B=%s\n' \
  "$URSULA_CUSTOMER" "$URSULA_DEVICE_A" "$URSULA_ORDER_A" "$URSULA_DEVICE_B" "$URSULA_ORDER_B" >>"$out"

# R47 — Vera: 2 aparelhos iguais, etiquetas diferentes (par não sugerido)
VERA_CUSTOMER=$(customer "Vera Lote E" 11999990005)
order_parts "$(order_new_device "$VERA_CUSTOMER" "Galaxy A60" '"Azul"' null null)"
VERA_DEVICE_A=$DEVICE_ID
VERA_ORDER_A=$ORDER_ID
status "$VERA_ORDER_A" ENTREGUE
sql "update service_orders set entry_date = now() - interval '40 days', departure_date = now() - interval '35 days', closed_at = now() - interval '35 days' where id = $VERA_ORDER_A"
order_parts "$(order_new_device "$VERA_CUSTOMER" "Galaxy A60" '"Verde"' null null)"
VERA_DEVICE_B=$DEVICE_ID
VERA_ORDER_B=$ORDER_ID
status "$VERA_ORDER_B" ENTREGUE
sql "update service_orders set entry_date = now() - interval '20 days', departure_date = now() - interval '15 days', closed_at = now() - interval '15 days' where id = $VERA_ORDER_B"
printf 'VERA_CUSTOMER=%s\nVERA_DEVICE_A=%s\nVERA_ORDER_A=%s\nVERA_DEVICE_B=%s\nVERA_ORDER_B=%s\n' \
  "$VERA_CUSTOMER" "$VERA_DEVICE_A" "$VERA_ORDER_A" "$VERA_DEVICE_B" "$VERA_ORDER_B" >>"$out"

# R48 — William: 2 aparelhos iguais sem etiqueta, passagens sem sobreposição (grupo candidato)
WILLIAM_CUSTOMER=$(customer "William Lote E" 11999990006)
order_parts "$(order_new_device "$WILLIAM_CUSTOMER" "Galaxy A70" null null null)"
WILLIAM_DEVICE_A=$DEVICE_ID
WILLIAM_ORDER_A=$ORDER_ID
status "$WILLIAM_ORDER_A" ENTREGUE
sql "update service_orders set entry_date = now() - interval '40 days', departure_date = now() - interval '35 days', closed_at = now() - interval '35 days' where id = $WILLIAM_ORDER_A"
order_parts "$(order_new_device "$WILLIAM_CUSTOMER" "Galaxy A70" null null null)"
WILLIAM_DEVICE_B=$DEVICE_ID
WILLIAM_ORDER_B=$ORDER_ID
status "$WILLIAM_ORDER_B" ENTREGUE
sql "update service_orders set entry_date = now() - interval '20 days', departure_date = now() - interval '15 days', closed_at = now() - interval '15 days' where id = $WILLIAM_ORDER_B"
# shellcheck disable=SC2140 # concatenação intencional dos 3 IDs
WILLIAM_GROUP="$WILLIAM_CUSTOMER-$WILLIAM_DEVICE_A"_"$WILLIAM_DEVICE_B"
printf 'WILLIAM_CUSTOMER=%s\nWILLIAM_DEVICE_A=%s\nWILLIAM_ORDER_A=%s\nWILLIAM_DEVICE_B=%s\nWILLIAM_ORDER_B=%s\nWILLIAM_GROUP=%s\n' \
  "$WILLIAM_CUSTOMER" "$WILLIAM_DEVICE_A" "$WILLIAM_ORDER_A" "$WILLIAM_DEVICE_B" "$WILLIAM_ORDER_B" "$WILLIAM_GROUP" >>"$out"

# R44 — Xavier: 1 aparelho com 2 OS (a mais nova aberta)
XAVIER_CUSTOMER=$(customer "Xavier Lote E" 11999990007)
order_parts "$(order_new_device "$XAVIER_CUSTOMER" "Galaxy A80" null null null)"
XAVIER_DEVICE=$DEVICE_ID
XAVIER_OLD_ORDER=$ORDER_ID
status "$XAVIER_OLD_ORDER" ENTREGUE
sql "update service_orders set entry_date = now() - interval '35 days', departure_date = now() - interval '30 days', closed_at = now() - interval '30 days' where id = $XAVIER_OLD_ORDER"
order_parts "$(order_existing_device "$XAVIER_DEVICE" "Voltou com falha")"
XAVIER_CURRENT_ORDER=$ORDER_ID
status "$XAVIER_CURRENT_ORDER" EM_ANDAMENTO
printf 'XAVIER_CUSTOMER=%s\nXAVIER_DEVICE=%s\nXAVIER_OLD_ORDER=%s\nXAVIER_CURRENT_ORDER=%s\nXAVIER_CURRENT_ORDER_CODE=OS-%04d\n' \
  "$XAVIER_CUSTOMER" "$XAVIER_DEVICE" "$XAVIER_OLD_ORDER" "$XAVIER_CURRENT_ORDER" "$XAVIER_CURRENT_ORDER" >>"$out"

# R46 (API) — merge de passagens sobrepostas deve responder 409 merge-overlapping-orders
r46_api_409 "$URSULA_DEVICE_A" "$URSULA_DEVICE_B"
printf 'R46_API_409=OK\n' >>"$out"

db_snapshot_save lote_e "${BASH_SOURCE[0]}" "$out"
cat "$out"
