#!/usr/bin/env bash
# Massa do lote A (Nova OS) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-seed.sh --reset` com a API da onda no ar. Cria via API (e, só para
# recuar datas, SQL) um cliente por situação de aparelho e grava os ids em $RUNS_DIR/scenario-lote_a.env,
# lido pelo Patrol e repassado aos testes (variáveis ${CARLA_ORDER} etc.).
#   Carla Lote A   -> aparelho com última OS ENTREGUE hoje (garantia vigente, 90 dias)
#   Diego Lote A   -> aparelho com última OS ENTREGUE há 200 dias (garantia vencida)
#   Elisa Lote A   -> aparelho com OS aberta
#   Fabio Lote A   -> aparelho com última OS DESCARTADO
#   Tales Lote A   -> como Diego, mas reservado ao f29 (nenhum outro flow abre OS para ele)
#   Gabi Lote A    -> cliente sem aparelho (criação atômica aparelho + OS)
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

order_new_device() { # customerId modelo
  api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Motorola\",\"model\":\"$2\"},\"colors\":[\"Preto\"]},\"problem\":\"Tela trincada\",\"warrantyDays\":90}"
}

status() { api PATCH "/v1/service-orders/$1/status" "{\"status\":\"$2\"}" >/dev/null; }

out="$RUNS_DIR/scenario-lote_a.env"
: >"$out"

add_case() { # prefixo nome telefone modelo [status_final] [dias_atras]
  local cid os so dev cpf
  cpf=$(bash "$S/cpfgen.sh")
  cid=$(api POST /v1/customer "{\"name\":\"$2\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$3\",\"isPrimary\":true}]}" | jget 'd["customerId"]')
  so=$(order_new_device "$cid" "$4")
  os=$(jget 'd["id"]' <<<"$so")
  dev=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$so")
  if [[ -n ${5:-} ]]; then status "$os" "$5"; fi
  if [[ -n ${6:-} ]]; then
    bash "$S/sql.sh" "update service_orders set entry_date = now() - interval '$(($6 + 5)) days',
      departure_date = now() - interval '$6 days', closed_at = now() - interval '$6 days' where id = $os" >/dev/null
  fi
  printf '%s_CUSTOMER=%s\n%s_ORDER=%s\n%s_DEVICE=%s\n%s_CPF=%s\n' "$1" "$cid" "$1" "$os" "$1" "$dev" "$1" "$cpf" >>"$out"
}

add_case CARLA "Carla Lote A" 11988880001 "Moto G84" ENTREGUE
add_case DIEGO "Diego Lote A" 11988880002 "Moto G54" ENTREGUE 200
add_case ELISA "Elisa Lote A" 11988880003 "Moto G24"
add_case FABIO "Fabio Lote A" 11988880004 "Moto E13" DESCARTADO
add_case TALES "Tales Lote A" 11988880016 "Moto G34" ENTREGUE 200
GABI_CPF=$(bash "$S/cpfgen.sh")
{
  printf 'GABI_CUSTOMER=%s\nGABI_CPF=%s\n' \
    "$(api POST /v1/customer "{\"name\":\"Gabi Lote A\",\"cpf\":\"$GABI_CPF\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"11988880005\",\"isPrimary\":true}]}" | jget 'd["customerId"]')" \
    "$GABI_CPF"
  printf "NEW_CUSTOMER_CPF=%s\n" "$(bash "$S/cpfgen.sh")"
  printf "QUICK_CUSTOMER_CPF=%s\n" "$(bash "$S/cpfgen.sh")"
} >>"$out"

cat "$out"
