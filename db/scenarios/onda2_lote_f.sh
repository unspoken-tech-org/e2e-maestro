#!/usr/bin/env bash
# Massa do lote F (Home, listagens e busca) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-reset.sh && db-seed.sh` com a API da onda no ar.
# Ids vão para $RUNS_DIR/scenario-lote_f.env:
#   Rita Lote F    -> 2 revisões abertas + 1 revisão encerrada (R49). A base (03_devices.sql)
#                     também tem 1 revisão aberta, então R49_OPEN_REVISIONS é contado no fim.
#   Sofia Lote F   -> 7 OS com tipo/marca exclusivos ("Lote F Tipo"/"Lote F Marca") cobrindo
#                     status (NOVO/ENTREGUE/PRONTO/AGUARDANDO/DESCARTADO), urgência, revisão e
#                     datas de entrada (hoje, 3d, 5d, 40d, 45d, 50d, 55d) para a paridade de
#                     filtros da listagem (R50 / D-2). Os 7 incluem a OS de origem da revisão.
#   Tiago Lote F   -> 2 OS com AP-, OS-, etiqueta e S/N conhecidos (R51); a segunda tem
#                     etiqueta/S/N sem similaridade com a primeira para a busca ser única.
#   Ursula Lote F  -> cliente sem aparelho (D-15: selo "Sem aparelhos").
#   Vanessa Lote F -> 30 OS (entrada de 1 a 30 dias atrás) para o scroll infinito de 12 e o
#                     rodapé "Fim da lista · 30 OS"; a mais antiga fica ENTREGUE (R52/A32).
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
# Snapshot do estado final do cenário (cache em ~/.cache/workshop-e2e-stack/db-snapshots):
# com a mesma massa/migrations/dia, restaura o dump em 1 psql em vez das dezenas de
# chamadas HTTP abaixo. Opt-out: E2E_DB_SNAPSHOT=0.
source "$S/db-snapshot.sh"
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
sql() { bash "$S/sql.sh" "$@" >/dev/null; }
sqlq() { bash "$S/sql.sh" "$1" | grep -Eo '^ *[0-9]+' | tr -d ' ' | head -1; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-lote_f.env"

rc=0
db_snapshot_try_restore lote_f "${BASH_SOURCE[0]}" "$out" || rc=$?
if [[ "$rc" == "0" ]]; then
  cat "$out"
  exit 0
fi
if [[ "$rc" != "1" ]]; then
  echo "[lote F] ERRO: snapshot restaurado mas sem token da API; verifique a API." >&2
  exit 1
fi

: >"$out"

customer() { # nome telefone [cpf]
  local cpf="${3:-$(bash "$S/cpfgen.sh")}"
  api POST /v1/customer "{\"name\":\"$1\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$2\",\"isPrimary\":true}]}" | jget 'd["customerId"]'
}

new_order() { # customerId tipo marca modelo label_json serial_json problema [extra_json]
  local extra=${8:-}
  api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"$2\",\"brand\":\"$3\",\"model\":\"$4\"},\"colors\":[\"Preto\"],\"label\":$5,\"serialNumber\":$6},\"problem\":\"$7\",\"warrantyDays\":90,\"technicianId\":1$extra}"
}

revision_order() { # deviceId originOrderId problema
  api POST /v1/service-orders "{\"customerDeviceId\":$1,\"problem\":\"$3\",\"warrantyDays\":90,\"revision\":true,\"originOrderId\":$2}"
}

order_parts() { # json
  ORDER_ID=$(jget 'd["id"]' <<<"$1")
  DEVICE_ID=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$1")
}

set_status() { api PATCH "/v1/service-orders/$1/status" "{\"status\":\"$2\"}" >/dev/null; }
set_urgency() { api PATCH "/v1/service-orders/$1/urgency" "{\"urgency\":$2}" >/dev/null; }
set_entry() { sql "update service_orders set entry_date = now() - interval '$2 days' where id = $1"; }
close_dates() { # orderId entryDaysAgo departureDaysAgo
  sql "update service_orders set entry_date = now() - interval '$2 days', departure_date = now() - interval '$3 days', closed_at = now() - interval '$3 days' where id = $1"
}

# ---------------------------------------------------------------------------
# R49 — Em revisão: 2 abertas + 1 encerrada (a encerrada só entra na listagem
# se o filtro `revision` não excluir OS fechadas; o card da Home nunca conta).
# ---------------------------------------------------------------------------
RITA_CUSTOMER=$(customer "Rita Lote F" 11955550001)

# Revisão aberta A (entrada há 10d, origem entregue há 55d)
order_parts "$(new_order "$RITA_CUSTOMER" "Celular" "Samsung" "Galaxy R1" null null "Tela trincada")"
RITA_ORIGIN_A=$ORDER_ID
RITA_DEVICE_A=$DEVICE_ID
set_status "$RITA_ORIGIN_A" EM_ANDAMENTO
set_status "$RITA_ORIGIN_A" ENTREGUE
close_dates "$RITA_ORIGIN_A" 60 55
order_parts "$(revision_order "$RITA_DEVICE_A" "$RITA_ORIGIN_A" "Voltou com falha")"
RITA_ORDER_A=$ORDER_ID
set_status "$RITA_ORDER_A" AGUARDANDO
set_entry "$RITA_ORDER_A" 10

# Revisão aberta B (entrada há 12d, origem entregue há 65d)
order_parts "$(new_order "$RITA_CUSTOMER" "Celular" "Samsung" "Galaxy R2" null null "Nao liga")"
RITA_ORIGIN_B=$ORDER_ID
RITA_DEVICE_B=$DEVICE_ID
set_status "$RITA_ORIGIN_B" EM_ANDAMENTO
set_status "$RITA_ORIGIN_B" ENTREGUE
close_dates "$RITA_ORIGIN_B" 70 65
order_parts "$(revision_order "$RITA_DEVICE_B" "$RITA_ORIGIN_B" "Voltou com falha")"
RITA_ORDER_B=$ORDER_ID
set_status "$RITA_ORDER_B" EM_ANDAMENTO
set_entry "$RITA_ORDER_B" 12

# Revisão encerrada C (entrada há 70d, entregue há 65d; origem entregue há 80d)
order_parts "$(new_order "$RITA_CUSTOMER" "Celular" "Samsung" "Galaxy R3" null null "Sem audio")"
RITA_ORIGIN_C=$ORDER_ID
RITA_CLOSED_DEVICE=$DEVICE_ID
set_status "$RITA_ORIGIN_C" EM_ANDAMENTO
set_status "$RITA_ORIGIN_C" ENTREGUE
close_dates "$RITA_ORIGIN_C" 85 80
order_parts "$(revision_order "$RITA_CLOSED_DEVICE" "$RITA_ORIGIN_C" "Voltou com falha")"
RITA_CLOSED_ORDER=$ORDER_ID
set_status "$RITA_CLOSED_ORDER" EM_ANDAMENTO
set_status "$RITA_CLOSED_ORDER" ENTREGUE
close_dates "$RITA_CLOSED_ORDER" 70 65

printf 'RITA_CUSTOMER=%s\nRITA_DEVICE_A=%s\nRITA_ORDER_A=%s\nRITA_DEVICE_B=%s\nRITA_ORDER_B=%s\nRITA_CLOSED_DEVICE=%s\nRITA_CLOSED_ORDER=%s\n' \
  "$RITA_CUSTOMER" "$RITA_DEVICE_A" "$RITA_ORDER_A" "$RITA_DEVICE_B" "$RITA_ORDER_B" \
  "$RITA_CLOSED_DEVICE" "$RITA_CLOSED_ORDER" >>"$out"

# D-15 — selos do card de clientes: Rita tem 3 aparelhos, 2 OS abertas e última
# visita na entrada da revisão A (há 10 dias); Ursula não tem aparelho.
URSULA_CUSTOMER=$(customer "Ursula Lote F" 11955550009)
printf 'URSULA_CUSTOMER=%s\nRITA_LAST_VISIT=%s\n' "$URSULA_CUSTOMER" \
  "$(python3 -c 'import datetime as d;print((d.date.today()-d.timedelta(days=10)).strftime("%d/%m/%Y"))')" >>"$out"

# ---------------------------------------------------------------------------
# R50 — Paridade de filtros (D-2) com tipo/marca exclusivos do lote.
# 7 OS: NOVO, EM_ANDAMENTO urgente, revisão AGUARDANDO (origem ENTREGUE),
# PRONTO urgente, ENTREGUE, DESCARTADO e a origem da revisão (ENTREGUE).
# ---------------------------------------------------------------------------
SOFIA_CUSTOMER=$(customer "Sofia Lote F" 11955550002)
R50_TYPE="Lote F Tipo"
R50_BRAND="Lote F Marca"

# F1 — NOVO, entrada hoje
order_parts "$(new_order "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "Modelo F1" null null "Nao liga")"
R50_NOVO=$ORDER_ID

# F2 — EM_ANDAMENTO urgente, entrada há 3d
order_parts "$(new_order "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "Modelo F2" null null "Nao liga" ',"urgency":true')"
R50_URGENT=$ORDER_ID
set_status "$R50_URGENT" EM_ANDAMENTO
set_entry "$R50_URGENT" 3

# F3 — origem ENTREGUE há 42d + revisão AGUARDANDO, entrada há 5d
order_parts "$(new_order "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "Modelo F3" null null "Tela trincada")"
R50_REVISION_ORIGIN=$ORDER_ID
R50_REVISION_DEVICE=$DEVICE_ID
set_status "$R50_REVISION_ORIGIN" EM_ANDAMENTO
set_status "$R50_REVISION_ORIGIN" ENTREGUE
close_dates "$R50_REVISION_ORIGIN" 45 42
order_parts "$(revision_order "$R50_REVISION_DEVICE" "$R50_REVISION_ORIGIN" "Voltou com falha")"
R50_REVISION=$ORDER_ID
set_status "$R50_REVISION" AGUARDANDO
set_entry "$R50_REVISION" 5

# F4 — PRONTO urgente, entrada há 40d. PRONTO zera a urgência ao mudar de status,
# então a flag é marcada depois (PATCH /urgency) para o filtro ter 2 urgentes.
order_parts "$(new_order "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "Modelo F4" null null "Sem audio")"
R50_READY_URGENT=$ORDER_ID
set_status "$R50_READY_URGENT" PRONTO
set_urgency "$R50_READY_URGENT" true
set_entry "$R50_READY_URGENT" 40

# F5 — ENTREGUE, entrada há 50d
order_parts "$(new_order "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "Modelo F5" null null "Nao carrega")"
R50_DELIVERED=$ORDER_ID
set_status "$R50_DELIVERED" EM_ANDAMENTO
set_status "$R50_DELIVERED" ENTREGUE
close_dates "$R50_DELIVERED" 50 45

# F6 — DESCARTADO, entrada há 55d
order_parts "$(new_order "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "Modelo F6" null null "Curto na placa")"
R50_DISPOSED=$ORDER_ID
set_status "$R50_DISPOSED" PRONTO
set_status "$R50_DISPOSED" DESCARTADO
close_dates "$R50_DISPOSED" 55 50

# Contagens por construção: o tipo/marca acima só existe nestas 7 OS.
printf 'SOFIA_CUSTOMER=%s\nR50_TYPE=%s\nR50_BRAND=%s\nR50_NOVO=%s\nR50_URGENT=%s\nR50_REVISION=%s\nR50_READY_URGENT=%s\nR50_DELIVERED=%s\nR50_DISPOSED=%s\nR50_BRAND_TOTAL=7\nR50_STATUS_NOVO=1\nR50_STATUS_MULTI=2\nR50_URGENCY_TOTAL=2\nR50_REVISION_TOTAL=1\n' \
  "$SOFIA_CUSTOMER" "$R50_TYPE" "$R50_BRAND" "$R50_NOVO" "$R50_URGENT" "$R50_REVISION" \
  "$R50_READY_URGENT" "$R50_DELIVERED" "$R50_DISPOSED" >>"$out"

# ---------------------------------------------------------------------------
# R51 — Busca AP-/OS-/número, CPF, telefone, cliente+marca; etiqueta e S/N não acham (01/12).
# ---------------------------------------------------------------------------
TIAGO_CPF=$(bash "$S/cpfgen.sh")
TIAGO_PHONE="11955550003"
TIAGO_CUSTOMER=$(customer "Tiago Lote F" "$TIAGO_PHONE" "$TIAGO_CPF")
TIAGO_LABEL="Etiqueta LoteF"
TIAGO_SERIAL="SN-LOTEF-001"

order_parts "$(new_order "$TIAGO_CUSTOMER" "Celular" "Motorola" "Moto F1" "\"$TIAGO_LABEL\"" "\"$TIAGO_SERIAL\"" "Nao carrega")"
TIAGO_DEVICE_A=$DEVICE_ID
TIAGO_ORDER_A=$ORDER_ID
set_status "$TIAGO_ORDER_A" EM_ANDAMENTO

# Etiqueta e S/N sem similaridade com os da OS A (busca por texto único).
order_parts "$(new_order "$TIAGO_CUSTOMER" "Celular" "Motorola" "Moto F2" '"Fita azul"' '"XYZ-987"' "Sem audio")"
TIAGO_DEVICE_B=$DEVICE_ID
TIAGO_ORDER_B=$ORDER_ID
set_status "$TIAGO_ORDER_B" PRONTO

printf 'TIAGO_CUSTOMER=%s\nTIAGO_CUSTOMER_NAME=Tiago Lote F\nTIAGO_CPF=%s\nTIAGO_PHONE=%s\nTIAGO_DEVICE_A=%s\nTIAGO_ORDER_A=%s\nTIAGO_ORDER_A_CODE=OS-%04d\nTIAGO_DEVICE_B=%s\nTIAGO_ORDER_B=%s\nTIAGO_ORDER_B_CODE=OS-%04d\nTIAGO_LABEL=%s\nTIAGO_SERIAL=%s\n' \
  "$TIAGO_CUSTOMER" "$TIAGO_CPF" "$TIAGO_PHONE" "$TIAGO_DEVICE_A" "$TIAGO_ORDER_A" "$TIAGO_ORDER_A" "$TIAGO_DEVICE_B" \
  "$TIAGO_ORDER_B" "$TIAGO_ORDER_B" "$TIAGO_LABEL" "$TIAGO_SERIAL" >>"$out"

# ---------------------------------------------------------------------------
# R52 — 30 OS para o scroll infinito de 12; a mais antiga ENTREGUE (filtro A32).
# Entradas de 1 a 30 dias atrás garantem a ordem. A grade de 3 colunas (DS v2) não
# enche o viewport com as 12 da 1ª página e o app já pede a 2ª (13d..24d); só a 3ª
# (25d..30d) depende do scroll.
# ---------------------------------------------------------------------------
VANESSA_CUSTOMER=$(customer "Vanessa Lote F" 11955550004)
VANESSA_ORDERS=()
for d in $(seq 1 30); do
  order_parts "$(new_order "$VANESSA_CUSTOMER" "Celular" "Samsung" "Galaxy V$(printf '%02d' "$d")" null null "Nao liga")"
  if [[ "$d" == 30 ]]; then
    set_status "$ORDER_ID" EM_ANDAMENTO
    set_status "$ORDER_ID" ENTREGUE
  else
    set_status "$ORDER_ID" EM_ANDAMENTO
  fi
  set_entry "$ORDER_ID" "$d"
  VANESSA_ORDERS+=("$ORDER_ID")
done

VANESSA_ORDER_25=${VANESSA_ORDERS[24]}
VANESSA_ORDER_30=${VANESSA_ORDERS[29]}
printf 'VANESSA_CUSTOMER=%s\nVANESSA_QUERY=Vanessa Lote F\nVANESSA_ORDER_25=%s\nVANESSA_ORDER_30=%s\nVANESSA_DELIVERED_ORDER=%s\nR52_TOTAL=30\nR52_PAGE_SIZE=12\n' \
  "$VANESSA_CUSTOMER" "$VANESSA_ORDER_25" "$VANESSA_ORDER_30" "$VANESSA_ORDER_30" >>"$out"

# ---------------------------------------------------------------------------
# Totais derivados (rodar no fim, depois de todos os lotes da massa)
# ---------------------------------------------------------------------------
# R49 esperado: só revisões abertas (mesma regra de serviceorder/statistics.sql).
R49_OPEN_REVISIONS=$(sqlq "select count(*) from service_orders where is_revision and device_status not in ('ENTREGUE','DESCARTADO')")
# Diagnóstico: total bruto de revisões (inclui encerradas) — é o que o filtro
# `revision` da listagem devolve hoje; o flow exige que a listagem iguale o card.
R49_ALL_REVISIONS=$(sqlq "select count(*) from service_orders where is_revision")
printf 'R49_OPEN_REVISIONS=%s\nR49_ALL_REVISIONS=%s\n' "$R49_OPEN_REVISIONS" "$R49_ALL_REVISIONS" >>"$out"

# R50 — rótulos do date range picker (1º dia do mês até hoje) e quantas das
# entradas recentes (hoje, 3d, 5d) caem nesse intervalo.
python3 - >>"$out" <<'PY'
import datetime as dt

M = ["janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho",
     "agosto", "setembro", "outubro", "novembro", "dezembro"]

today = dt.date.today()
first = today.replace(day=1)


def label(day):
    return f"{day.day}, .*{day.day} de {M[day.month - 1]} de {day.year}.*"


recent = [today, today - dt.timedelta(days=3), today - dt.timedelta(days=5)]
count = sum(1 for day in recent if first <= day <= today)

print(f"R50_RANGE_START_LABEL={label(first)}")
print(f"R50_RANGE_END_LABEL={label(today)}")
print(f"R50_RANGE_COUNT={count}")
PY

db_snapshot_save lote_f "${BASH_SOURCE[0]}" "$out"
cat "$out"
