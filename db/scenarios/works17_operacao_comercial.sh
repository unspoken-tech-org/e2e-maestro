#!/usr/bin/env bash
# Massa do módulo `operacao-comercial-os` (WORKS-17: features 8.5, 8.16, 8.18 e 8.19).
# Rodar depois de `db-seed.sh --reset` com a API da branch no ar.
# Ids vão para $RUNS_DIR/scenario-operacao-comercial.env:
#   Lia Comercial   -> 3 OS PRONTO com ciclos conhecidos (2/8/4 dias; geral 4,7 e
#                      Celular 3,0), 1 OS AGUARDANDO sem contato (alerta "Sem contato")
#                      1 OS em andamento com contato automático SENT ("Automático")
#                      e 2 aparelhos sem OS (referência de prazo na Nova OS).
#   Mila Comercial  -> aparelho Notebook sem OS (Nova OS + modal PRONTO da 8.19).
#
# A base (03_devices.sql) tem o aparelho 6 PRONTO com `last_update` recente; ele entra
# no ciclo médio e no alerta "Prontos para retirada". Para os números desta massa serem
# determinísticos, o aparelho 6 vira ENTREGUE (nenhum flow do grupo depende dele).
set -euo pipefail
S="$(cd "$(dirname "$0")/../../scripts" && pwd)"
source "$S/lib.sh"   # RUNS_DIR (respeita E2E_RUNS_DIR por stack)
api() { bash "$S/api-seed.sh" "$@"; }  # garante o catálogo (Opção B)
sql() { bash "$S/sql.sh" "$@" >/dev/null; }
sqlq() { bash "$S/sql.sh" "$1" | grep -Eo '^ *[0-9]+' | tr -d ' ' | head -1; }
jget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

out="$RUNS_DIR/scenario-operacao-comercial.env"
: >"$out"

customer() { # nome telefone
  local cpf
  cpf=$(bash "$S/cpfgen.sh")
  api POST /v1/customer "{\"name\":\"$1\",\"cpf\":\"$cpf\",\"gender\":\"F\",\"phones\":[{\"name\":\"Celular\",\"number\":\"$2\",\"isPrimary\":true}]}" | jget 'd["customerId"]'
}

new_device() { # customerId tipo marca modelo
  api POST /v1/customer-devices "{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"$2\",\"brand\":\"$3\",\"model\":\"$4\"},\"colors\":[\"Preto\"]}" | jget 'd["id"]'
}

new_order() { # customerId tipo marca modelo problema
  api POST /v1/service-orders "{\"newDevice\":{\"customerId\":$1,\"typeBrandModel\":{\"type\":\"$2\",\"brand\":\"$3\",\"model\":\"$4\"},\"colors\":[\"Preto\"]},\"problem\":\"$5\",\"warrantyDays\":90}"
}

order_parts() { # json
  ORDER_ID=$(jget 'd["id"]' <<<"$1")
}

status() { api PATCH "/v1/service-orders/$1/status" "{\"status\":\"$2\"}" >/dev/null; }

# Templates de notificação: o reset trunca `notification_templates`, cujo seed vive na
# migration V24 (não nos SQLs base V19). Reinsere os textos padrão habilitados.
sql "insert into notification_templates (\"key\", body, enabled) values ('SERVICE_ORDER_CREATED', 'Olá {cliente}, recebemos seu {aparelho} (OS #{os}). Assim que houver novidade, avisaremos por aqui!', true), ('SERVICE_ORDER_READY', 'Olá {cliente}, seu {aparelho} (OS #{os}) está pronto para retirada! Valor: {valor}.', true) on conflict (\"key\") do update set body = excluded.body, enabled = true, updated_at = now()"

# Aparelho 6 da base deixa de ser PRONTO para os ciclos/alertas serem exatos.
sql "update service_orders set device_status = 'ENTREGUE', departure_date = now() - interval '1 day', closed_at = now() - interval '1 day', last_update = now() - interval '1 day' where id = 6"

# ---------------------------------------------------------------------------
# Lia — ciclos conhecidos (geral 4,7 dias; Celular 3,0; Notebook 8,0)
# ---------------------------------------------------------------------------
LIA_CUSTOMER=$(customer "Lia Comercial" 11988880001)

# C1: Celular, entrada há 20d, primeiro PRONTO há 18d => ciclo de 2 dias.
order_parts "$(new_order "$LIA_CUSTOMER" "Celular" "Samsung" "Galaxy S23" "Tela trincada")"
LIA_READY_ORDER_1=$ORDER_ID
status "$LIA_READY_ORDER_1" PRONTO
sql "update service_orders set entry_date = now() - interval '20 days', last_update = now() - interval '18 days' where id = $LIA_READY_ORDER_1"
sql "update service_order_history set history_date = now() - interval '18 days' where id_service_order = $LIA_READY_ORDER_1 and field_name = 'device_status' and new_value = 'PRONTO'"

# C2: Notebook, entrada há 30d, primeiro PRONTO há 22d => ciclo de 8 dias.
order_parts "$(new_order "$LIA_CUSTOMER" "Notebook" "Dell" "Inspiron 15" "Não liga")"
LIA_READY_ORDER_2=$ORDER_ID
status "$LIA_READY_ORDER_2" PRONTO
sql "update service_orders set entry_date = now() - interval '30 days', last_update = now() - interval '22 days' where id = $LIA_READY_ORDER_2"
sql "update service_order_history set history_date = now() - interval '22 days' where id_service_order = $LIA_READY_ORDER_2 and field_name = 'device_status' and new_value = 'PRONTO'"

# C3: Celular, entrada há 40d, primeiro PRONTO há 36d => ciclo de 4 dias.
order_parts "$(new_order "$LIA_CUSTOMER" "Celular" "Samsung" "Galaxy S23" "Bateria viciada")"
LIA_READY_ORDER_3=$ORDER_ID
status "$LIA_READY_ORDER_3" PRONTO
sql "update service_orders set entry_date = now() - interval '40 days', last_update = now() - interval '36 days' where id = $LIA_READY_ORDER_3"
sql "update service_order_history set history_date = now() - interval '36 days' where id_service_order = $LIA_READY_ORDER_3 and field_name = 'device_status' and new_value = 'PRONTO'"

# C4: AGUARDANDO sem contato há 10 dias => alerta "Sem contato" (1 aguardando, 0 não aprovados).
order_parts "$(new_order "$LIA_CUSTOMER" "Celular" "Samsung" "Galaxy S23" "Câmera embaçada")"
LIA_WAITING_ORDER=$ORDER_ID
status "$LIA_WAITING_ORDER" AGUARDANDO
sql "update service_orders set entry_date = now() - interval '10 days', last_update = now() - interval '10 days' where id = $LIA_WAITING_ORDER"

# C5: EM_ANDAMENTO com contato automático SENT (badge "Automático" na aba Contatos).
order_parts "$(new_order "$LIA_CUSTOMER" "Notebook" "Dell" "Inspiron 15" "Teclado falhando")"
LIA_AUTO_ORDER=$ORDER_ID
status "$LIA_AUTO_ORDER" EM_ANDAMENTO
sql "update service_orders set entry_date = now() - interval '3 days' where id = $LIA_AUTO_ORDER"
LIA_PHONE=$(sqlq "select p.id from phones p join customer_phones cp on cp.id_phone = p.id where cp.id_customer = $LIA_CUSTOMER limit 1")
LIA_AUTO_CONTACT=$(sqlq "insert into customer_contact (id_service_order, id_technician, phone, phone_id, device_status, type, has_made_contact, last_contact, conversation, automated, delivery_status) values ($LIA_AUTO_ORDER, 1, '11988880001', $LIA_PHONE, 'EM_ANDAMENTO', 'mensagem', true, now() - interval '1 day', 'Aviso automático de teste (E2E)', true, 'SENT') returning id")

# Aparelhos sem OS para a referência de prazo da Nova OS (Celular e Notebook).
LIA_DEVICE=$(new_device "$LIA_CUSTOMER" "Celular" "Samsung" "Galaxy S23")

# ---------------------------------------------------------------------------
# Mila — aparelho Notebook sem OS para o fluxo de Nova OS + modal PRONTO (8.19)
# ---------------------------------------------------------------------------
MILA_CUSTOMER=$(customer "Mila Comercial" 11988880002)
MILA_DEVICE=$(new_device "$MILA_CUSTOMER" "Notebook" "Dell" "Inspiron 15")

{
  printf 'LIA_CUSTOMER=%s\nLIA_READY_ORDER_1=%s\nLIA_READY_ORDER_2=%s\nLIA_READY_ORDER_3=%s\n' \
    "$LIA_CUSTOMER" "$LIA_READY_ORDER_1" "$LIA_READY_ORDER_2" "$LIA_READY_ORDER_3"
  printf 'LIA_WAITING_ORDER=%s\nLIA_AUTO_ORDER=%s\nLIA_AUTO_CONTACT=%s\nLIA_DEVICE=%s\n' \
    "$LIA_WAITING_ORDER" "$LIA_AUTO_ORDER" "$LIA_AUTO_CONTACT" "$LIA_DEVICE"
  printf 'MILA_CUSTOMER=%s\nMILA_DEVICE=%s\n' "$MILA_CUSTOMER" "$MILA_DEVICE"
} >>"$out"
