#!/usr/bin/env bash
# Massa da prevenção de duplicatas no catálogo (WORKS-78), usada pelos flows f28_catalog_*.
# Rodar depois de `db-seed.sh --reset`. Tudo nasce pela API e os ids vão para
# $RUNS_DIR/scenario-catalogo.env, que run-flow.sh repassa aos flows como `-e`.
#   Olga Catalogo  -> dona dos aparelhos que põem tipos, marcas e modelos em uso:
#                     lavadora electrolux lte12, lavadora brastemp bwk11 e
#                     cafeteira panasonic nc88 (o forno de bancada não tem modelo panasonic)
#   Um cliente sem aparelho por flow: USE, CREATE, OTHER e NONE
# Cada flow erra o nome de uma marca diferente, então a ordem entre eles não importa.
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por worker)
api() { bash "$S/api.sh" "$@"; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-catalogo.env"
: >"$out"
put() { printf '%s=%s\n' "$1" "$2" >>"$out"; }

customer() { # nome telefone
  api POST /v1/customer "{\"name\":\"$1\",\"cpf\":\"$(bash "$S/cpfgen.sh")\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$2\",\"isPrimary\":true}]}" | jget 'd["customerId"]'
}

add_device() { # prefixo tipo marca modelo -> <prefixo>_TYPE, _BRAND e _MODEL
  local device
  device=$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$OLGA,\"typeBrandModel\":{\"type\":\"$2\",\"brand\":\"$3\",\"model\":\"$4\"},\"colors\":[\"Grafite\"]},\"problem\":\"Nao liga\",\"warrantyDays\":90}" | jget 'd["customerDevice"]["id"]')
  device=$(api GET "/v1/customer-devices/$device")
  put "$1_TYPE" "$(jget 'd["typeId"]' <<<"$device")"
  put "$1_BRAND" "$(jget 'd["brandId"]' <<<"$device")"
  put "$1_MODEL" "$(jget 'd["modelId"]' <<<"$device")"
}

OLGA=$(customer "Olga Catalogo" 11977770000)
add_device CAT_ELECTROLUX lavadora electrolux lte12
add_device CAT_BRASTEMP lavadora brastemp bwk11
add_device CAT_PANASONIC cafeteira panasonic nc88
put CAT_OVEN_TYPE "$(api POST /v1/type '{"type":"forno de bancada"}' | jget 'd["idType"]')"

put CAT_USE_CUSTOMER "$(customer "Paula Catalogo" 11977770001)"
put CAT_CREATE_CUSTOMER "$(customer "Quenia Catalogo" 11977770002)"
put CAT_OTHER_CUSTOMER "$(customer "Rosa Catalogo" 11977770003)"
put CAT_NONE_CUSTOMER "$(customer "Sonia Catalogo" 11977770004)"

# Conferência do estado gravado (flows/scripts/catalog_state.js): loopback e chave própria.
put CAT_API_URL "http://127.0.0.1:${E2E_API_PORT:-8085}"
put CAT_API_KEY "$(bash "$S/keygen.sh" --role ADMIN --name e2e-catalog-check)"

echo "[f28_catalogo_duplicatas] massa gravada em $out"
