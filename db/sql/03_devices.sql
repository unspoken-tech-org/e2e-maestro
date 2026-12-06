-- 03_devices.sql
-- Ordens de serviço (service_orders), aparelhos físicos (customer_devices), pagamentos,
-- contatos e histórico cobrindo todos os 8 status de ServiceOrderStatusEnum, flags (urgência,
-- revisão), pagamentos parciais/quitados e contatos feitos/pendentes (schema V26 / WORKS-51).
--
-- Desde a V26 a OS não guarda mais cliente, tipo/marca/modelo nem cores: esses dados vivem no
-- aparelho físico (customer_devices) e cada OS aponta para ele por id_customer_device (NOT NULL).
-- O trigger da V20 que criava o aparelho sozinho foi removido, então a massa insere o aparelho
-- antes da OS. O vínculo continua 1:1 (customer_devices.id = service_orders.id), igual ao
-- backfill da V20, o que preserva o índice único de "uma OS aberta por aparelho".

BEGIN;

INSERT INTO customer_devices (
    id,
    id_customer,
    id_brand_model_type,
    color_ids,
    created_at,
    updated_at
) VALUES
    (1, 1, 1, ARRAY[1],    NOW() - INTERVAL '1 day',  NOW() - INTERVAL '1 day'),
    (2, 1, 2, ARRAY[2, 3], NOW() - INTERVAL '3 days', NOW() - INTERVAL '3 days'),
    (3, 2, 3, ARRAY[3],    NOW() - INTERVAL '5 days', NOW() - INTERVAL '5 days'),
    (4, 3, 4, ARRAY[4],    NOW() - INTERVAL '6 days', NOW() - INTERVAL '6 days'),
    (5, 5, 5, ARRAY[2],    NOW() - INTERVAL '7 days', NOW() - INTERVAL '7 days'),
    (6, 1, 6, ARRAY[1],    NOW() - INTERVAL '8 days', NOW() - INTERVAL '8 days'),
    (7, 6, 1, ARRAY[1, 4], NOW() - INTERVAL '15 days', NOW() - INTERVAL '15 days'),
    (8, 6, 3, ARRAY[5],    NOW() - INTERVAL '20 days', NOW() - INTERVAL '20 days');

INSERT INTO service_orders (
    id,
    id_customer_device,
    device_status,
    id_technician,
    entry_date,
    departure_date,
    problem,
    observation,
    budget,
    budget_fee,
    service_value,
    budget_fee_collected,
    has_urgency,
    is_revision,
    last_update,
    last_viewed_at
) VALUES
(
    1, 1, 'NOVO', NULL,
    NOW() - INTERVAL '1 day', NULL,
    'Tela trincada após queda',
    'Sem capinha e sem película',
    NULL, 0.00, NULL, false,
    false, false,
    NOW() - INTERVAL '1 day', NOW() - INTERVAL '2 hours'
),
(
    2, 2, 'EM_ANDAMENTO', 1,
    NOW() - INTERVAL '3 days', NULL,
    'Bateria descarregando rapidamente',
    'Cliente precisa para viagem',
    'Troca de bateria original', 50.00, 350.00, true,
    true, false,
    NOW() - INTERVAL '12 hours', NOW() - INTERVAL '1 hour'
),
(
    3, 3, 'AGUARDANDO', 2,
    NOW() - INTERVAL '5 days', NULL,
    'Não liga após pico de energia',
    'Acompanha fonte original',
    'Reparo na placa-mãe e troca do jack DC', 0.00, 450.00, false,
    false, false,
    NOW() - INTERVAL '1 day', NOW() - INTERVAL '3 hours'
),
(
    4, 4, 'APROVADO', 1,
    NOW() - INTERVAL '6 days', NULL,
    'Conector USB-C com mau contato',
    NULL,
    'Substituição do conector de carga', 0.00, 320.00, false,
    false, false,
    NOW() - INTERVAL '2 days', NOW() - INTERVAL '4 hours'
),
(
    5, 5, 'NAO_APROVADO', 3,
    NOW() - INTERVAL '7 days', NULL,
    'Superaquecimento e desligamento',
    'Controle não entregue',
    'Limpeza completa + metal líquido + cooler', 40.00, 580.00, true,
    false, false,
    NOW() - INTERVAL '3 days', NULL
),
(
    6, 6, 'PRONTO', 2,
    NOW() - INTERVAL '8 days', NULL,
    'Teclado com teclas falhando',
    'Retorno de revisão',
    'Troca do teclado ABNT2', 0.00, 280.00, false,
    false, true,
    NOW() - INTERVAL '6 hours', NOW() - INTERVAL '30 minutes'
),
(
    7, 7, 'ENTREGUE', 1,
    NOW() - INTERVAL '15 days', NOW() - INTERVAL '10 days',
    'Troca de módulo frontal completo',
    'Entregue com nota de garantia',
    'Módulo frontal AMOLED', 0.00, 600.00, false,
    false, false,
    NOW() - INTERVAL '10 days', NULL
),
(
    8, 8, 'DESCARTADO', 3,
    NOW() - INTERVAL '20 days', NOW() - INTERVAL '12 days',
    'Oxidação severa na placa',
    'Cliente autorizou descarte ecológico',
    NULL, 0.00, NULL, false,
    false, false,
    NOW() - INTERVAL '12 days', NULL
);

INSERT INTO payments (
    id,
    id_service_order,
    payment_date,
    payment_type,
    payment_value,
    category,
    received_by
) VALUES
    (1, 2, NOW() - INTERVAL '3 days',  'pix',      50.00,  'taxa_orcamento', 'Carlos Silva'),
    (2, 4, NOW() - INTERVAL '2 days',  'debito',   120.00, 'servicos',       'Carlos Silva'),
    (3, 5, NOW() - INTERVAL '7 days',  'dinheiro', 40.00,  'taxa_orcamento', 'Roberto Almeida'),
    (4, 6, NOW() - INTERVAL '1 day',   'pix',      100.00, 'servicos',       'Mariana Souza'),
    (5, 7, NOW() - INTERVAL '11 days', 'credito',  300.00, 'servicos',       'Carlos Silva'),
    (6, 7, NOW() - INTERVAL '10 days', 'pix',      300.00, 'servicos',       'Carlos Silva');

INSERT INTO customer_contact (
    id,
    id_service_order,
    id_technician,
    phone,
    device_status,
    type,
    has_made_contact,
    last_contact,
    conversation
) VALUES
    (1, 2, 1, '11999991111', 'EM_ANDAMENTO', 'ligacao',  false, NOW() - INTERVAL '12 hours', 'Tentativa sem atendimento'),
    (2, 3, 2, '11999992222', 'AGUARDANDO',   'whatsapp', true,  NOW() - INTERVAL '1 day',    'Orçamento enviado, cliente vai confirmar'),
    (3, 5, 3, '11999995555', 'NAO_APROVADO', 'ligacao',  true,  NOW() - INTERVAL '3 days',   'Cliente optou por não realizar o reparo'),
    (4, 6, 2, '11999991111', 'PRONTO',       'mensagem', true,  NOW() - INTERVAL '6 hours',  'Avisado que o notebook está pronto para retirada');

INSERT INTO service_order_history (
    id,
    id_service_order,
    history_date,
    field_name,
    old_value,
    new_value
) VALUES
    (1, 2, NOW() - INTERVAL '2 days',  'device_status', 'NOVO',         'EM_ANDAMENTO'),
    (2, 2, NOW() - INTERVAL '2 days',  'urgency',       'false',        'true'),
    (3, 6, NOW() - INTERVAL '1 day',   'revision',      'false',        'true'),
    (4, 7, NOW() - INTERVAL '13 days', 'device_status', 'NOVO',         'EM_ANDAMENTO'),
    (5, 7, NOW() - INTERVAL '10 days', 'device_status', 'PRONTO',       'ENTREGUE');

SELECT setval(pg_get_serial_sequence('service_orders', 'id'), COALESCE((SELECT MAX(id) FROM service_orders), 1), true);
SELECT setval(pg_get_serial_sequence('customer_devices', 'id'), COALESCE((SELECT MAX(id) FROM customer_devices), 1), true);
SELECT setval(pg_get_serial_sequence('payments', 'id'), COALESCE((SELECT MAX(id) FROM payments), 1), true);
SELECT setval(pg_get_serial_sequence('customer_contact', 'id'), COALESCE((SELECT MAX(id) FROM customer_contact), 1), true);
SELECT setval(pg_get_serial_sequence('service_order_history', 'id'), COALESCE((SELECT MAX(id) FROM service_order_history), 1), true);

COMMIT;
