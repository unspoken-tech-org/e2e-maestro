#!/usr/bin/env bash
# Massa do lote C (Status, encerramento e garantia) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-reset.sh && db-seed.sh` com a API da onda no ar.
# Ids vão para $RUNS_DIR/scenario-lote_c.env:
#   Lucas Lote C    -> OS PRONTO com garantia 90d (R22: entrega confirma prazo/data)
#   Maria Lote C    -> OS PRONTO sem garantia (R24: modal "Esta OS está sem garantia")
#   Nando Lote C    -> OS PRONTO com garantia 90d (R23: cancelar modal não altera nada)
#   Otavio Lote C   -> OS AGUARDANDO com garantia 90d (R25: NAO_APROVADO apaga e trava garantia)
#   Paula Lote C    -> 1ª OS ENTREGUE + 2ª OS revisão urgente AGUARDANDO 60d (R26/R27)
#   Quiteria Lote C -> OS EM_ANDAMENTO com garantia 90d (R28: garantia editável só fora de encerrada/NAO_APROVADO)
#   Rafael Lote C   -> 1ª OS ENTREGUE há 200d (90d vencida) + 2ª OS PRONTO 60d (R29: garantia do aparelho = última ENTREGUE)
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-lote_c.env"
: >"$out"

add_simple() { # prefixo nome telefone modelo status warranty_json(90|null)
  local cpf cid so oid dev
  cpf=$(bash "$S/cpfgen.sh")
  cid=$(api POST /v1/customer "{\"name\":\"$2\",\"cpf\":\"$cpf\",\"gender\":\"M\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$3\",\"isPrimary\":true}]}" | jget 'd["customerId"]')
  so=$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$cid,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Samsung\",\"model\":\"$4\"},\"colors\":[\"Preto\"]},\"problem\":\"Sem áudio\",\"warrantyDays\":$6,\"technicianId\":1}")
  oid=$(jget 'd["id"]' <<<"$so")
  dev=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$so")
  if [[ "$5" != "NOVO" ]]; then
    api PATCH "/v1/service-orders/$oid/status" "{\"status\":\"$5\"}" >/dev/null
  fi
  if [[ "$6" == "null" ]]; then
    bash "$S/sql.sh" "update service_orders set warranty_days = null where id = $oid" >/dev/null
  fi
  printf '%s_CUSTOMER=%s\n%s_DEVICE=%s\n%s_ORDER=%s\n%s_ORDER_CODE=OS-%04d\n' \
    "$1" "$cid" "$1" "$dev" "$1" "$oid" "$1" "$oid" >>"$out"
}

add_two_orders() { # prefixo nome telefone modelo origin_days_ago second_status second_warranty revision(true|false) urgency(true|false)
  local cpf cid so origin dev second rev_fields=""
  cpf=$(bash "$S/cpfgen.sh")
  cid=$(api POST /v1/customer "{\"name\":\"$2\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$3\",\"isPrimary\":true}]}" | jget 'd["customerId"]')
  so=$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$cid,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Samsung\",\"model\":\"$4\"},\"colors\":[\"Azul\"]},\"problem\":\"Tela trincada\",\"warrantyDays\":90}")
  origin=$(jget 'd["id"]' <<<"$so")
  dev=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$so")
  api PATCH "/v1/service-orders/$origin/status" '{"status":"ENTREGUE"}' >/dev/null
  if [[ -n "$5" && "$5" != "0" ]]; then
    bash "$S/sql.sh" "update service_orders set entry_date = now() - interval '$(($5 + 5)) days',
      departure_date = now() - interval '$5 days', closed_at = now() - interval '$5 days' where id = $origin" >/dev/null
  fi
  [[ "$8" == "true" ]] && rev_fields=",\"revision\":true,\"originOrderId\":$origin"
  second=$(api POST /v1/service-orders "{\"customerDeviceId\":$dev,\"problem\":\"Voltou com falha\",\"warrantyDays\":$7,\"hasUrgency\":$9$rev_fields}" | jget 'd["id"]')
  if [[ "$6" != "NOVO" ]]; then
    api PATCH "/v1/service-orders/$second/status" "{\"status\":\"$6\"}" >/dev/null
  fi
  printf '%s_CUSTOMER=%s\n%s_DEVICE=%s\n%s_ORIGIN=%s\n%s_ORDER=%s\n%s_ORDER_CODE=OS-%04d\n' \
    "$1" "$cid" "$1" "$dev" "$1" "$origin" "$1" "$second" "$1" "$second" >>"$out"
}

add_simple LUCAS    "Lucas Lote C"    11988880001 "Galaxy S21" PRONTO       90
add_simple MARIA    "Maria Lote C"    11988880002 "Galaxy S22" PRONTO       null
add_simple NANDO    "Nando Lote C"    11988880003 "Galaxy S23" PRONTO       90
add_simple OTAVIO   "Otavio Lote C"   11988880004 "Galaxy A54" AGUARDANDO   90
add_two_orders PAULA  "Paula Lote C"  11988880005 "Galaxy A34" 10  AGUARDANDO 60 true  true
add_simple QUITERIA "Quiteria Lote C" 11988880006 "Galaxy M54" EM_ANDAMENTO 90
add_two_orders RAFAEL "Rafael Lote C" 11988880007 "Galaxy S24" 200 PRONTO     60 false false

cat "$out"
