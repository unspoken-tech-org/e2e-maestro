-- scenarios/pagination_customers.sql
-- Delta opcional: adiciona 30 clientes sintéticos para testar paginação / scroll infinito.
-- Aplicar após os SQLs base:
--   bash workshop-e2e-stack/scripts/db-seed.sh --reset scenarios/pagination_customers.sql

BEGIN;

DO $$
DECLARE
    i INT;
    j INT;
    v_base TEXT;
    v_s1 INT;
    v_s2 INT;
    v_d1 INT;
    v_d2 INT;
    v_cpf TEXT;
    v_customer_id INT;
    v_phone_id INT;
BEGIN
    FOR i IN 1..30 LOOP
        v_base := lpad((900000000 + i)::text, 9, '0');
        v_s1 := 0;
        FOR j IN 1..9 LOOP
            v_s1 := v_s1 + substring(v_base, j, 1)::int * (11 - j);
        END LOOP;
        v_d1 := (v_s1 * 10) % 11;
        IF v_d1 = 10 THEN v_d1 := 0; END IF;

        v_s2 := v_d1 * 2;
        FOR j IN 1..9 LOOP
            v_s2 := v_s2 + substring(v_base, j, 1)::int * (12 - j);
        END LOOP;
        v_d2 := (v_s2 * 10) % 11;
        IF v_d2 = 10 THEN v_d2 := 0; END IF;

        v_cpf := v_base || v_d1::text || v_d2::text;

        INSERT INTO customers (name, cpf, gender, email)
        VALUES (
            format('Cliente Paginação %s', lpad(i::text, 2, '0')),
            v_cpf,
            CASE WHEN i % 2 = 0 THEN 'Feminino' ELSE 'Masculino' END,
            format('paginacao.%s@example.com', lpad(i::text, 2, '0'))
        )
        RETURNING id INTO v_customer_id;

        INSERT INTO phones (number, alias)
        VALUES (
            format('1197000%s', lpad(i::text, 4, '0')),
            'Celular'
        )
        RETURNING id INTO v_phone_id;

        INSERT INTO customer_phones (id_customer, id_phone, is_main, alias)
        VALUES (v_customer_id, v_phone_id, true, 'Celular');
    END LOOP;
END $$;

SELECT setval(pg_get_serial_sequence('customers', 'id'), COALESCE((SELECT MAX(id) FROM customers), 1), true);
SELECT setval(pg_get_serial_sequence('phones', 'id'), COALESCE((SELECT MAX(id) FROM phones), 1), true);

COMMIT;
