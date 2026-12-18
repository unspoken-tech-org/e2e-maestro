#!/usr/bin/env bash
# Massa da Etapa 5e (Feature 25 — CPF ou CNPJ numérico e alfanumérico, W2-F2 + W2-B6).
# Rodar depois de `db-seed.sh --reset` com a API da Onda 2 (V22 / W2-B5 + W2-B6) no ar.
# Cria via API clientes CNPJ sem `gender` e grava os dados em $RUNS_DIR/scenario-w2f2_cnpj.env.
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }
fmt_cnpj() {
  python3 -c 'import sys; c=sys.argv[1]; print(f"{c[:2]}.{c[2:5]}.{c[5:8]}/{c[8:12]}-{c[12:]}")' "$1"
}

out="$RUNS_DIR/scenario-w2f2_cnpj.env"
: >"$out"

CNPJ_NUM_RAW=$(bash "$S/cnpjgen.sh")
CNPJ_NUM_FMT=$(fmt_cnpj "$CNPJ_NUM_RAW")
CNPJ_ALPHA_RAW=$(bash "$S/cnpjgen.sh" --alpha)
CNPJ_ALPHA_FMT=$(fmt_cnpj "$CNPJ_ALPHA_RAW")
NEW_CNPJ_ALPHA_RAW=$(bash "$S/cnpjgen.sh" --alpha)
NEW_CNPJ_ALPHA_FMT=$(fmt_cnpj "$NEW_CNPJ_ALPHA_RAW")

CNPJ_NUM_CUSTOMER=$(api POST /v1/customer "{\"name\":\"Oficina Alfa Ltda\",\"cpf\":\"$CNPJ_NUM_RAW\",\"phones\":[{\"name\":\"Comercial\",\"number\":\"1133330001\",\"isPrimary\":true}]}" | jget 'd["customerId"]')
CNPJ_ALPHA_CUSTOMER=$(api POST /v1/customer "{\"name\":\"Tech Beta S/A\",\"cpf\":\"$CNPJ_ALPHA_RAW\",\"phones\":[{\"name\":\"Comercial\",\"number\":\"1133330002\",\"isPrimary\":true}]}" | jget 'd["customerId"]')

# Sexo na Ficha: cliente CPF com sexo Masculino para editar e persistir.
GENDER_CPF_RAW=$(bash "$S/cpfgen.sh")
GENDER_CPF_CUSTOMER=$(api POST /v1/customer "{\"name\":\"Paulo Sexo Ficha\",\"cpf\":\"$GENDER_CPF_RAW\",\"gender\":\"M\",\"phones\":[{\"name\":\"Celular\",\"number\":\"11933330004\",\"isPrimary\":true}]}" | jget 'd["customerId"]')

so=$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$CNPJ_ALPHA_CUSTOMER,\"typeBrandModel\":{\"type\":\"Notebook\",\"brand\":\"Dell\",\"model\":\"Latitude CNPJ\"},\"colors\":[\"Preto\"]},\"problem\":\"Fonte queimada\",\"warrantyDays\":90}")
CNPJ_ALPHA_ORDER=$(jget 'd["id"]' <<<"$so")

cat >>"$out" <<EOF
CNPJ_NUM_CUSTOMER=$CNPJ_NUM_CUSTOMER
CNPJ_NUM_RAW=$CNPJ_NUM_RAW
CNPJ_NUM_FMT=$CNPJ_NUM_FMT
CNPJ_ALPHA_CUSTOMER=$CNPJ_ALPHA_CUSTOMER
CNPJ_ALPHA_RAW=$CNPJ_ALPHA_RAW
CNPJ_ALPHA_FMT=$CNPJ_ALPHA_FMT
CNPJ_ALPHA_ORDER=$CNPJ_ALPHA_ORDER
NEW_CNPJ_ALPHA_RAW=$NEW_CNPJ_ALPHA_RAW
NEW_CNPJ_ALPHA_FMT=$NEW_CNPJ_ALPHA_FMT
GENDER_CPF_CUSTOMER=$GENDER_CPF_CUSTOMER
EOF

echo "[w2f2_cnpj] massa gravada em $out"
