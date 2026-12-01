#!/usr/bin/env bash
# Massa do lote D (OS encerrada) da Etapa 5c — §5.1 do PLANO_E2E_MAESTRO.md.
# Rodar depois de `db-reset.sh && db-seed.sh` com a API da onda no ar.
# Ids vão para .runs/scenario-lote_d.env:
#   Ana Lote D     -> OS ENTREGUE agora, garantia 90d (R30 só leitura, R31 sugere revisão, R33 pagamento, R34 contatos)
#   Bruno Lote D   -> OS ENTREGUE há 200d, garantia 90d vencida (R31: nova OS cobrável)
#   Carla Lote D   -> OS DESCARTADO (R32 sem "Abrir nova OS", R33 pagamento bloqueado)
#   Diego Lote D   -> OS ENTREGUE há 5d, entrada há 10d, garantia 90d, fora da janela de desfazer (R35)
#   Edu Lote D     -> OS EM_ANDAMENTO, entrada há 10d (R36)
#   Flavia Lote D  -> OS EM_ANDAMENTO 30d, encerrada ENTREGUE agora (R37/R38)
#   Gabriel Lote D -> OS PRONTO, encerrada DESCARTADO agora (R39)
#   Helena Lote D  -> OS ENTREGUE agora + OS posterior aberta no mesmo aparelho (R40)
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
api() { bash "$S/api.sh" "$@"; }
sql() { bash "$S/sql.sh" "$@" >/dev/null; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$S/../.runs/scenario-lote_d.env"
: >"$out"

add() { # prefixo nome telefone modelo status_intermediario status_final warranty
  local cpf cid so oid dev
  cpf=$(bash "$S/cpfgen.sh")
  cid=$(api POST /v1/customer "{\"name\":\"$2\",\"cpf\":\"$cpf\",\"gender\":\"M\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$3\",\"isPrimary\":true}]}" | jget 'd["customerId"]')
  so=$(api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$cid,\"typeBrandModel\":{\"type\":\"Celular\",\"brand\":\"Motorola\",\"model\":\"$4\"},\"colors\":[\"Preto\"]},\"problem\":\"Nao liga\",\"warrantyDays\":$7,\"technicianId\":1}")
  oid=$(jget 'd["id"]' <<<"$so")
  dev=$(jget 'd["customerDeviceId"] if "customerDeviceId" in d else d["customerDevice"]["id"]' <<<"$so")
  # entrada há 10 dias para dar espaço às correções de data
  sql "update devices set entry_date = now() - interval '10 days' where id = $oid"
  for st in $5 $6; do
    [[ "$st" == "-" ]] && continue
    api PATCH "/v1/service-orders/$oid/status" "{\"status\":\"$st\"}" >/dev/null
  done
  printf '%s_CUSTOMER=%s\n%s_DEVICE=%s\n%s_ORDER=%s\n%s_ORDER_CODE=OS-%04d\n' \
    "$1" "$cid" "$1" "$dev" "$1" "$oid" "$1" "$oid" >>"$out"
  LAST_ORDER=$oid
  LAST_DEVICE=$dev
}

add ANA     "Ana Lote D"     11977770001 "Moto G10" EM_ANDAMENTO ENTREGUE    90
add BRUNO   "Bruno Lote D"   11977770002 "Moto G20" EM_ANDAMENTO ENTREGUE    90
sql "update devices set entry_date = now() - interval '205 days', departure_date = now() - interval '200 days',
  closed_at = now() - interval '200 days' where id = $LAST_ORDER"
add CARLA   "Carla Lote D"   11977770003 "Moto G30" PRONTO       DESCARTADO  90
add DIEGO   "Diego Lote D"   11977770004 "Moto G40" EM_ANDAMENTO ENTREGUE    90
sql "update devices set departure_date = now() - interval '5 days', closed_at = now() - interval '5 days' where id = $LAST_ORDER"
add EDU     "Edu Lote D"     11977770005 "Moto G50" EM_ANDAMENTO -           90
add FLAVIA  "Flavia Lote D"  11977770006 "Moto G60" EM_ANDAMENTO ENTREGUE    30
add GABRIEL "Gabriel Lote D" 11977770007 "Moto G70" PRONTO       DESCARTADO  90
add HELENA  "Helena Lote D"  11977770008 "Moto G80" EM_ANDAMENTO ENTREGUE    90
next=$(api POST /v1/service-orders "{\"customerDeviceId\":$LAST_DEVICE,\"problem\":\"Voltou\",\"warrantyDays\":90,\"technicianId\":1}" | jget 'd["id"]')
printf 'HELENA_NEXT_ORDER=%s\n' "$next" >>"$out"

# R41 (API) — desfazer encerramento após a janela de 4h deve responder
# 409 service-order.undo-close.expired.
add RONALDO "Ronaldo Lote D" 11977770009 "Moto G90" EM_ANDAMENTO ENTREGUE 90
sql "update devices set departure_date = now() - interval '5 hours', closed_at = now() - interval '5 hours' where id = $LAST_ORDER"
code=$(curl -s -o "$S/../.runs/scenario-api-body" -w '%{http_code}' -X POST \
  "http://127.0.0.1:8085/v1/service-orders/$LAST_ORDER/undo-close" \
  -H "Authorization: Bearer $(cat "$S/../.runs/scenario-api-token")" -H 'Content-Type: application/json')
error=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("code",""))' "$S/../.runs/scenario-api-body")
if [[ "$code" != "409" || "$error" != *"undo-close.expired"* ]]; then
  echo "[lote D] R41: esperado 409 service-order.undo-close.expired, recebido HTTP $code ($error)" >&2
  exit 1
fi
printf 'R41_API_409=OK\n' >>"$out"

# Rótulos do date picker (Material, pt-BR) e datas esperadas para R35/R36 (relativos a hoje)
python3 - >>"$out" <<'PY'
import datetime as dt
M=["janeiro","fevereiro","março","abril","maio","junho","julho","agosto","setembro","outubro","novembro","dezembro"]
t=dt.date.today()
lab=lambda d: f"{d.day}, .* de {M[d.month-1]} de {d.year}.*"
v=t-dt.timedelta(days=2); f=t+dt.timedelta(days=1)
print(f"PICK_VALID_LABEL={lab(v)}")
print(f"PICK_FUTURE_LABEL={lab(f)}")
print(f"PICK_VALID_DATE={v:%d/%m/%Y}")
print(f"PICK_FUTURE_INPUT={f:%d/%m/%Y}")
print(f"PICK_VALID_WARRANTY_UNTIL={(v+dt.timedelta(days=90)):%d/%m/%Y}")
print(f"DIEGO_DEPARTURE_DATE={(t-dt.timedelta(days=5)):%d/%m/%Y}")
PY

cat "$out"
