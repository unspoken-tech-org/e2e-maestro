-- 02_customers.sql
-- Clientes e telefones sintéticos cobrindo caminho feliz, gênero legado, acentuação,
-- múltiplos telefones, cliente sem aparelhos e cliente com múltiplos aparelhos (v1.28.0 / V19).

BEGIN;

INSERT INTO customers (id, name, cpf, gender, email) VALUES
    (1, 'Ana Beatriz Silva',       '15881399803', 'Feminino',  'ana.beatriz@example.com'),
    (2, 'João Pedro Oliveira',     '69879730917', 'Masculino', 'joao.pedro@example.com'),
    (3, 'Maria Clara Mendes',      '11417075350', 'FEMALE',    NULL),
    (4, 'Pedro Henrique Costa',    '64556815177', 'MALE',      'pedro.costa@example.com'),
    (5, 'Érica Conceição Araújo',  '88447294072', 'Outro',     'erica.araujo@example.com'),
    (6, 'Lucas Ferreira Santos',   '55761698757', 'Masculino', 'lucas.santos@example.com');

INSERT INTO phones (id, number, alias) VALUES
    (1, '11999991111', 'Celular Principal'),
    (2, '11999991112', 'Recado Trabalho'),
    (3, '11999992222', 'WhatsApp'),
    (4, '11999993333', 'Pessoal'),
    (5, '11999994444', 'Celular'),
    (6, '11999995555', 'WhatsApp'),
    (7, '11999996661', 'Celular'),
    (8, '11999996662', 'Residencial');

INSERT INTO customer_phones (id_customer, id_phone, is_main, alias) VALUES
    (1, 1, true,  'Celular Principal'),
    (1, 2, false, 'Recado Trabalho'),
    (2, 3, true,  'WhatsApp'),
    (3, 4, true,  'Pessoal'),
    (4, 5, true,  'Celular'),
    (5, 6, true,  'WhatsApp'),
    (6, 7, true,  'Celular'),
    (6, 8, false, 'Residencial');

SELECT setval(pg_get_serial_sequence('customers', 'id'), COALESCE((SELECT MAX(id) FROM customers), 1), true);
SELECT setval(pg_get_serial_sequence('phones', 'id'), COALESCE((SELECT MAX(id) FROM phones), 1), true);

COMMIT;
