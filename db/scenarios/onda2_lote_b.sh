#!/usr/bin/env bash
# Massa do lote B (Detalhes da OS: revisão e cobrança) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-seed.sh --reset` com a API da onda no ar. Cada caso tem um aparelho com uma
# OS de origem ENTREGUE e uma 2ª OS aberta; ids vão para $RUNS_DIR/scenario-lote_b.env.
#   Helena Lote B -> 2ª OS cobrável com pagamento (R17: marcar revisão -> 409 has-payments)
#   Igor Lote B   -> 2ª OS aberta como revisão (R18: saldo R$ 0,00 e pagamento desabilitado)
#   Julia Lote B  -> 2ª OS aberta como revisão (R19: desmarcar com confirmação, mantém origem)
#   Kaio Lote B   -> origem ENTREGUE há 200 dias, 2ª OS cobrável (R20: marcar depois, garantia vencida)
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-lote_b.env"
: >"$out"

add_case() { # prefixo nome telefone modelo revisao(true|false) [dias_atras] [pagamento]
  local cpf cid so origin dev second
  cpf=$(bash "$S/cpfgen.sh")
  cid=$(api POST /v1/customer "{\"name\":\"$2\",\"cpf\":\"$cpf\",\"gender\":\"M\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$3\",\"isPrimary\":true}]}" | jget 'd["customerId"]')
  so=$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$cid,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Samsung\",\"model\":\"$4\"},\"colors\":[\"Azul\"]},\"problem\":\"Não carrega\",\"warrantyDays\":90}")
  origin=$(jget 'd["id"]' <<<"$so")
  dev=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$so")
  api PATCH "/v1/service-orders/$origin/status" '{"status":"ENTREGUE"}' >/dev/null
  if [[ -n ${6:-} ]]; then
    bash "$S/sql.sh" "update service_orders set entry_date = now() - interval '$(($6 + 5)) days',
      departure_date = now() - interval '$6 days', closed_at = now() - interval '$6 days' where id = $origin" >/dev/null
  fi
  local rev_fields=""
  [[ $5 == true ]] && rev_fields=",\"revision\":true,\"originOrderId\":$origin"
  second=$(api POST /v1/service-orders "{\"customerDeviceId\":$dev,\"problem\":\"Não carrega de novo\",\"budgetFee\":${7:-0},\"warrantyDays\":90$rev_fields}" | jget 'd["id"]')
  if [[ -n ${7:-} ]]; then
    api POST /v1/payment "{\"deviceId\":$second,\"paymentType\":\"PIX\",\"value\":$7,\"category\":\"TAXA_ORCAMENTO\",\"receivedBy\":\"Caixa\"}" >/dev/null
  fi
  printf '%s_CUSTOMER=%s\n%s_DEVICE=%s\n%s_ORIGIN=%s\n%s_ORDER=%s\n%s_ORDER_CODE=OS-%04d\n' \
    "$1" "$cid" "$1" "$dev" "$1" "$origin" "$1" "$second" "$1" "$second" >>"$out"
}

add_case HELENA "Helena Lote B" 11977770001 "Galaxy A15" false "" 50.00
add_case IGOR "Igor Lote B" 11977770002 "Galaxy A25" true
add_case JULIA "Julia Lote B" 11977770003 "Galaxy A35" true
add_case KAIO "Kaio Lote B" 11977770004 "Galaxy A55" false 200

cat "$out"
