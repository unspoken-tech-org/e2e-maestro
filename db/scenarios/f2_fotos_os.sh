#!/usr/bin/env bash
# Massa das fotos da OS (F2/WORKS-118), usada pelos flows f2_*.
# Rodar depois de `db-seed.sh --reset` com a API da onda no ar e o gateway S3 do
# harness de pé (`db-up.sh` sobe ambos). Tudo nasce pela API — intenção, PUT na URL
# assinada e confirmação — e os ids vão para $RUNS_DIR/scenario-fotos.env, que
# run-flow.sh repassa aos flows como `-e`.
#   Tania Fotos -> OS EM_ANDAMENTO, técnica Mariana Souza, com 3 fotos confirmadas:
#                  ENTRADA, DEFEITO e PRONTO (o flow exclui a PRONTO em nome de
#                  Carlos Silva e confere a trilha em "Fotos excluídas").
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por worker) e E2E_ROOT
api() { bash "$S/api.sh" "$@"; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

FIXTURES="$E2E_ROOT/db/fixtures/fotos"
FOTO="$FIXTURES/foto.webp"
THUMB="$FIXTURES/foto_thumb.webp"
[[ -f "$FOTO" && -f "$THUMB" ]] || { echo "[f2_fotos_os] ERRO: fixtures ausentes em $FIXTURES." >&2; exit 1; }
SIZE="$(wc -c <"$FOTO")"
THUMB_SIZE="$(wc -c <"$THUMB")"
TECH_ID=2   # Mariana Souza (db/sql/01_catalog.sql): técnica da OS e das fotos

out="$RUNS_DIR/scenario-fotos.env"
: >"$out"
put() { printf '%s=%s\n' "$1" "$2" >>"$out"; }

cpf="$(bash "$S/cpfgen.sh")"
customer=$(api POST /v1/customer \
  "{\"name\":\"Tania Fotos\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"11955550000\",\"isPrimary\":true}]}" |
  jget 'd["customerId"]')
order=$(api POST /v1/service-orders \
  "{\"newDevice\":{\"customerId\":$customer,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Samsung\",\"model\":\"Galaxy S23\"},\"colors\":[\"Preto\"]},\"problem\":\"Camera embacada\",\"warrantyDays\":90,\"technicianId\":$TECH_ID}" |
  jget 'd["id"]')

# Uma foto por categoria: intenção -> PUT do arquivo exato (Content-Length assinado) -> confirmação.
add_photo() { # categoria -> id da foto confirmada
  local intent photo_id full_url thumb_url
  intent=$(api POST "/v1/service-orders/$order/photos" \
    "{\"category\":\"$1\",\"technicianId\":$TECH_ID,\"contentType\":\"image/webp\",\"sizeBytes\":$SIZE,\"thumbnailSizeBytes\":$THUMB_SIZE,\"width\":960,\"height\":720}")
  photo_id=$(jget 'd["photoId"]' <<<"$intent")
  full_url=$(jget 'd["uploadUrl"]' <<<"$intent")
  thumb_url=$(jget 'd["thumbnailUploadUrl"]' <<<"$intent")
  curl -sS -f -o /dev/null -X PUT "$full_url" -H 'Content-Type: image/webp' --data-binary "@$FOTO"
  curl -sS -f -o /dev/null -X PUT "$thumb_url" -H 'Content-Type: image/webp' --data-binary "@$THUMB"
  api POST "/v1/service-orders/$order/photos/$photo_id/confirm" >/dev/null
  printf '%s' "$photo_id"
}

put FOTOS_CUSTOMER "$customer"
put FOTOS_ORDER "$order"
put FOTOS_ORDER_CODE "OS-$(printf '%04d' "$order")"
put FOTOS_TECH "Mariana Souza"
put FOTOS_ENTRADA_PHOTO "$(add_photo ENTRADA)"
put FOTOS_DEFEITO_PHOTO "$(add_photo DEFEITO)"
put FOTOS_PRONTO_PHOTO "$(add_photo PRONTO)"

# Conferência do flow (flows/scripts/photos_state.js): loopback da API e chave própria
# (autenticar com a chave do app derrubaria a sessão do navegador).
put PHOTOS_API_URL "http://127.0.0.1:${E2E_API_PORT:-8085}"
put PHOTOS_API_KEY "$(bash "$S/keygen.sh" --role ADMIN --name e2e-photos-check)"

echo "[f2_fotos_os] massa gravada em $out"
cat "$out"
