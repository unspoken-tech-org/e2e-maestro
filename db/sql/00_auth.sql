-- 00_auth.sql
-- Chaves de API sintéticas exclusivas para E2E (compatível com v1.28.0 / V19).
-- ATENÇÃO: api_keys.key_value armazena o hash SHA-256 em hex minúsculo (V14).
-- Os valores em texto plano correspondentes estão em workshop-e2e-stack/.env.example:
--   ID 1 (ADMIN ativa):            workshop-e2e-stack-admin-key-synthetic-0001
--   ID 2 (SERVICE já vinculada):   workshop-e2e-stack-service-bound-synthetic-0002  (testa 409 device.bound)
--   ID 3 (SERVICE revogada):       workshop-e2e-stack-revoked-synthetic-0003        (testa 401 credencial inativa)

BEGIN;

INSERT INTO api_keys (
    id,
    key_value,
    client_name,
    user_identifier,
    platform,
    role,
    description,
    active,
    bound_device_id,
    bound_at,
    token_version
) VALUES
(
    1,
    'cb882401b6b44a493d36b76207da6f14b448a50b5dc4b76a2062af4b6a1d4df7',
    'workshop-e2e-stack-admin',
    'e2e-admin',
    'WEB',
    'ADMIN',
    'Chave sintética ADMIN padrão para E2E (ignora bound_device_id)',
    true,
    NULL,
    NULL,
    0
),
(
    2,
    '0efc150e94fab8fef817ee27b7b64e412d12328a45e5fc1e2c27140a7a3dfb0e',
    'workshop-e2e-stack-service-bound',
    'e2e-service-bound',
    'WEB',
    'SERVICE',
    'Chave sintética SERVICE já vinculada a outro dispositivo (testa 409)',
    true,
    'other-device-bound-e2e-9999',
    NOW() - INTERVAL '1 day',
    0
),
(
    3,
    'c31c6c537ca86d55cb185ae0d65af6ca1d4cdab8f742f654307d22ef63c9471e',
    'workshop-e2e-stack-revoked',
    'e2e-revoked',
    'WEB',
    'SERVICE',
    'Chave sintética inativa/revogada (testa 401)',
    false,
    NULL,
    NULL,
    0
)
ON CONFLICT (key_value) DO NOTHING;

SELECT setval(pg_get_serial_sequence('api_keys', 'id'), COALESCE((SELECT MAX(id) FROM api_keys), 1), true);

COMMIT;
