-- scenarios/device_novo_payment_block.sql
-- Delta opcional: aparelho em status NOVO dedicado a validar bloqueio de pagamento
-- ou regras de transição que exigem status posterior a NOVO.
-- Aplicar após os SQLs base:
--   bash e2e-maestro/scripts/db-seed.sh --reset scenarios/device_novo_payment_block.sql

BEGIN;

INSERT INTO devices (
    id_customer,
    id_brand_model_type,
    device_status,
    id_technician,
    entry_date,
    problem,
    observation,
    budget_fee,
    budget_fee_collected,
    color_ids,
    has_urgency,
    is_revision,
    last_update
) VALUES (
    4,
    1,
    'NOVO',
    NULL,
    NOW(),
    'Cenário E2E: bloqueio de pagamento em status NOVO',
    'Aparelho isolado para testes de validação de pagamento',
    0.00,
    false,
    ARRAY[1],
    false,
    false,
    NOW()
);

SELECT setval(pg_get_serial_sequence('devices', 'id'), COALESCE((SELECT MAX(id) FROM devices), 1), true);

COMMIT;
