#!/usr/bin/env bash
# Massa do lote A (Nova OS) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-seed.sh --reset` com a API da onda no ar. Cria via API (e, só para
# recuar datas, SQL) um cliente por situação de aparelho e grava os ids em .runs/scenario-lote_a.env,
# que run-flow.sh repassa aos flows como `-e` (variáveis ${CARLA_ORDER} etc.).
#   Carla Lote A   -> aparelho com última OS ENTREGUE hoje (garantia vigente, 90 dias)
#   Diego Lote A   -> aparelho com última OS ENTREGUE há 200 dias (garantia vencida)
#   Elisa Lote A   -> aparelho com OS aberta
#   Fabio Lote A   -> aparelho com última OS DESCARTADO
#   Gabi Lote A    -> cliente sem aparelho (criação atômica aparelho + OS)
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
api() { bash "$S/api.sh" "$@"; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

customer() { # nome telefone
  local cpf
  cpf=$(bash "$S/cpfgen.sh")
  api POST /v1/customer "{\"name\":\"$1\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$2\",\"isPrimary\":true}]}" | jget 'd["customerId"]'
}

order_new_device() { # customerId modelo
  api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Motorola\",\"model\":\"$2\"},\"colors\":[\"Preto\"]},\"problem\":\"Tela trincada\",\"warrantyDays\":90}"
}

status() { api PATCH "/v1/service-orders/$1/status" "{\"status\":\"$2\"}" >/dev/null; }

out="$S/../.runs/scenario-lote_a.env"
: >"$out"

add_case() { # prefixo nome telefone modelo [status_final] [dias_atras]
  local cid os so dev
  cid=$(customer "$2" "$3")
  so=$(order_new_device "$cid" "$4")
  os=$(jget 'd["id"]' <<<"$so")
  dev=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$so")
  if [[ -n ${5:-} ]]; then status "$os" "$5"; fi
  if [[ -n ${6:-} ]]; then
    bash "$S/sql.sh" "update devices set entry_date = now() - interval '$(($6 + 5)) days',
      departure_date = now() - interval '$6 days', closed_at = now() - interval '$6 days' where id = $os" >/dev/null
  fi
  printf '%s_CUSTOMER=%s\n%s_ORDER=%s\n%s_DEVICE=%s\n' "$1" "$cid" "$1" "$os" "$1" "$dev" >>"$out"
}

add_case CARLA "Carla Lote A" 11988880001 "Moto G84" ENTREGUE
add_case DIEGO "Diego Lote A" 11988880002 "Moto G54" ENTREGUE 200
add_case ELISA "Elisa Lote A" 11988880003 "Moto G24"
add_case FABIO "Fabio Lote A" 11988880004 "Moto E13" DESCARTADO
printf 'GABI_CUSTOMER=%s\n' "$(customer "Gabi Lote A" 11988880005)" >>"$out"

printf "NEW_CUSTOMER_CPF=%s\n" "$(bash "$S/cpfgen.sh")" >>"$out"

cat "$out"
