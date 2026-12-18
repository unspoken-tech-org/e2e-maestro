#!/usr/bin/env bash
# Massa da leitura de etiqueta (A1/WORKS-167), usada pelos grupos label_scan* do Patrol.
# Rodar depois de `db-seed.sh --reset`. Tudo nasce pela API e os ids vão para
# $RUNS_DIR/scenario-label_scan.env, lido pelo Patrol e repassado aos testes.
# O app roda com a câmera fake e o FakeLabelExtractor da API (perfil local): a fixture FULL
# lê Brastemp / BRM54 / "Purificador de Água" / série SN-TESTE-0001 / V127.
#   Com catálogo (padrão; A1_CATALOG=0 pula, ver a1_leitura_etiqueta_sem_catalogo.sh):
#     tipo "Purificador de Água", marca Brastemp e modelo BRM54 no catálogo
#     Sara Etiqueta  -> purificador com série SN-TESTE-0001, sem OS          (SERIAL)
#     Mauro Etiqueta -> dois purificadores sem série: um livre com 220V e um com OS aberta
#                                                                          (MODEL_WITHOUT_SERIAL)
#   Sempre:
#     Nina Etiqueta  -> sem aparelho (NONE; a série está com Sara: serialOnOtherCustomer)
#     Otto Etiqueta  -> sem aparelho (câmera em retrato/paisagem)
#     Vera Etiqueta  -> celular Samsung Galaxy S23 com 220V (Tensão manual / Outros Aparelhos)
#     Lia Etiqueta   -> sem aparelho (leitura sem match, qualidade ruim, vazia ou parcial)
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-label_scan.env"
: >"$out"
put() { printf '%s=%s\n' "$1" "$2" >>"$out"; }

customer() { # nome telefone
  api POST /v1/customer "{\"name\":\"$1\",\"cpf\":\"$(bash "$S/cpfgen.sh")\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$2\",\"isPrimary\":true}]}" | jget 'd["customerId"]'
}

device() { # cliente tipo marca modelo [série] -> id do aparelho, sem OS
  local serial=""
  [[ -n "${5:-}" ]] && serial=",\"serialNumber\":\"$5\""
  api POST /v1/customer-devices "{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"$2\",\"brand\":\"$3\",\"model\":\"$4\"},\"colors\":[\"Branco\"]$serial}" | jget 'd["id"]'
}

voltage() { # aparelho tensão
  api PATCH "/v1/customer-devices/$1" "{\"voltage\":\"$2\"}" >/dev/null
}

if [[ "${A1_CATALOG:-1}" == 1 ]]; then
  sara=$(customer "Sara Etiqueta" 11966660001)
  put LS_SERIAL_CUSTOMER "$sara"
  put LS_SERIAL_DEVICE "$(device "$sara" "Purificador de Água" Brastemp BRM54 SN-TESTE-0001)"

  mauro=$(customer "Mauro Etiqueta" 11966660002)
  put LS_MWS_CUSTOMER "$mauro"
  free=$(device "$mauro" "Purificador de Água" Brastemp BRM54)
  voltage "$free" V220
  put LS_MWS_FREE_DEVICE "$free"
  put LS_MWS_BUSY_DEVICE "$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$mauro,\"typeBrandModel\":{\"type\":\"Purificador de Água\",\"brand\":\"Brastemp\",\"model\":\"BRM54\"},\"colors\":[\"Preto\"]},\"problem\":\"Vazando\",\"warrantyDays\":90}" | jget 'd["customerDevice"]["id"]')"
fi

put LS_NONE_CUSTOMER "$(customer "Nina Etiqueta" 11966660003)"
put LS_CAMERA_CUSTOMER "$(customer "Otto Etiqueta" 11966660004)"
vera=$(customer "Vera Etiqueta" 11966660005)
put LS_VOLTAGE_CUSTOMER "$vera"
other=$(device "$vera" Celular Samsung "Galaxy S23")
voltage "$other" V220
put LS_VOLTAGE_OTHER_DEVICE "$other"
put LS_READ_CUSTOMER "$(customer "Lia Etiqueta" 11966660006)"

# Conferência do estado gravado: loopback e chave própria.
put LS_API_URL "http://127.0.0.1:${E2E_API_PORT:-8085}"
put LS_API_KEY "$(bash "$S/keygen.sh" --role ADMIN --name e2e-label-scan-check)"

echo "[a1_leitura_etiqueta] massa gravada em $out"
cat "$out"
