-- scenarios/device_novo_payment_block.sql
-- Delta opcional: OS em status NOVO dedicada a validar bloqueio de pagamento
-- ou regras de transição que exigem status posterior a NOVO.
-- Aplicar após os SQLs base:
--   bash workshop-e2e-stack/scripts/db-seed.sh --reset scenarios/device_novo_payment_block.sql
--
-- Desde a V26 o aparelho físico precisa existir antes da OS (id_customer_device NOT NULL e o
-- trigger da V20 não existe mais). O INSERT do customer_devices usa o próximo id da sequence,
-- exatamente como o trigger fazia, então a OS nova continua recebendo o mesmo id de antes.

BEGIN;

WITH cd AS (
    INSERT INTO customer_devices (id_customer, id_brand_model_type, color_ids)
    VALUES (4, 1, ARRAY[1])
    RETURNING id
)
INSERT INTO service_orders (
    id_customer_device,
    device_status,
    id_technician,
    entry_date,
    problem,
    observation,
    budget_fee,
    budget_fee_collected,
    has_urgency,
    is_revision,
    last_update
)
SELECT
    cd.id,
    'NOVO',
    NULL,
    NOW(),
    'Cenário E2E: bloqueio de pagamento em status NOVO',
    'Aparelho isolado para testes de validação de pagamento',
    0.00,
    false,
    false,
    false,
    NOW()
FROM cd;

SELECT setval(pg_get_serial_sequence('service_orders', 'id'), COALESCE((SELECT MAX(id) FROM service_orders), 1), true);
SELECT setval(pg_get_serial_sequence('customer_devices', 'id'), COALESCE((SELECT MAX(id) FROM customer_devices), 1), true);

COMMIT;
