-- 03_devices.sql
-- Aparelhos, pagamentos, contatos e histórico cobrindo todos os 8 status de DeviceStatusEnum,
-- flags (urgência, revisão), pagamentos parciais/quitados e contatos feitos/pendentes (v1.28.0 / V19).

BEGIN;

INSERT INTO devices (
    id,
    id_customer,
    id_brand_model_type,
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
    color_ids,
    has_urgency,
    is_revision,
    last_update,
    last_viewed_at
) VALUES
(
    1, 1, 1, 'NOVO', NULL,
    NOW() - INTERVAL '1 day', NULL,
    'Tela trincada após queda',
    'Sem capinha e sem película',
    NULL, 0.00, NULL, false,
    ARRAY[1], false, false,
    NOW() - INTERVAL '1 day', NOW() - INTERVAL '2 hours'
),
(
    2, 1, 2, 'EM_ANDAMENTO', 1,
    NOW() - INTERVAL '3 days', NULL,
    'Bateria descarregando rapidamente',
    'Cliente precisa para viagem',
    'Troca de bateria original', 50.00, 350.00, true,
    ARRAY[2, 3], true, false,
    NOW() - INTERVAL '12 hours', NOW() - INTERVAL '1 hour'
),
(
    3, 2, 3, 'AGUARDANDO', 2,
    NOW() - INTERVAL '5 days', NULL,
    'Não liga após pico de energia',
    'Acompanha fonte original',
    'Reparo na placa-mãe e troca do jack DC', 0.00, 450.00, false,
    ARRAY[3], false, false,
    NOW() - INTERVAL '1 day', NOW() - INTERVAL '3 hours'
),
(
    4, 3, 4, 'APROVADO', 1,
    NOW() - INTERVAL '6 days', NULL,
    'Conector USB-C com mau contato',
    NULL,
    'Substituição do conector de carga', 0.00, 320.00, false,
    ARRAY[4], false, false,
    NOW() - INTERVAL '2 days', NOW() - INTERVAL '4 hours'
),
(
    5, 5, 5, 'NAO_APROVADO', 3,
    NOW() - INTERVAL '7 days', NULL,
    'Superaquecimento e desligamento',
    'Controle não entregue',
    'Limpeza completa + metal líquido + cooler', 40.00, 580.00, true,
    ARRAY[2], false, false,
    NOW() - INTERVAL '3 days', NULL
),
(
    6, 1, 6, 'PRONTO', 2,
    NOW() - INTERVAL '8 days', NULL,
    'Teclado com teclas falhando',
    'Retorno de revisão',
    'Troca do teclado ABNT2', 0.00, 280.00, false,
    ARRAY[1], false, true,
    NOW() - INTERVAL '6 hours', NOW() - INTERVAL '30 minutes'
),
(
    7, 6, 1, 'ENTREGUE', 1,
    NOW() - INTERVAL '15 days', NOW() - INTERVAL '10 days',
    'Troca de módulo frontal completo',
    'Entregue com nota de garantia',
    'Módulo frontal AMOLED', 0.00, 600.00, false,
    ARRAY[1, 4], false, false,
    NOW() - INTERVAL '10 days', NULL
),
(
    8, 6, 3, 'DESCARTADO', 3,
    NOW() - INTERVAL '20 days', NOW() - INTERVAL '12 days',
    'Oxidação severa na placa',
    'Cliente autorizou descarte ecológico',
    NULL, 0.00, NULL, false,
    ARRAY[5], false, false,
    NOW() - INTERVAL '12 days', NULL
);

INSERT INTO payments (
    id,
    id_device,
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
    id_device,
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

INSERT INTO device_history (
    id,
    id_device,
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

SELECT setval(pg_get_serial_sequence('devices', 'id'), COALESCE((SELECT MAX(id) FROM devices), 1), true);
SELECT setval(pg_get_serial_sequence('payments', 'id'), COALESCE((SELECT MAX(id) FROM payments), 1), true);
SELECT setval(pg_get_serial_sequence('customer_contact', 'id'), COALESCE((SELECT MAX(id) FROM customer_contact), 1), true);
SELECT setval(pg_get_serial_sequence('device_history', 'id'), COALESCE((SELECT MAX(id) FROM device_history), 1), true);

COMMIT;
