-- scenarios/debug_rich_edge_cases.sql
-- Massa rica e reutilizável para debug/QA: scroll infinito de clientes e OS, grupos de
-- aparelhos duplicados, filtros de data de saída/alertas, ficha do cliente com vários
-- telefones, detalhes longos de OS, garantia e casos de borda.
--
-- Funciona tanto sobre os SQLs base (01_catalog/02_customers/03_devices) quanto sobre o
-- seed de QA (--qa), pois seleciona catálogo, técnicos e cores dinamicamente e não usa
-- IDs hardcoded. Datas são relativas a NOW() para não envelhecer.
--
-- Uso:
--   bash workshop-e2e-stack/scripts/db-seed.sh --reset scenarios/debug_rich_edge_cases.sql
--   bash workshop-e2e-stack/scripts/db-seed.sh --reset --qa scenarios/debug_rich_edge_cases.sql

BEGIN;

DO $$
DECLARE
    c_statuses CONSTANT text[] := ARRAY[
        'NOVO', 'EM_ANDAMENTO', 'AGUARDANDO', 'APROVADO',
        'NAO_APROVADO', 'PRONTO', 'ENTREGUE', 'DESCARTADO'
    ];
    c_close_offsets CONSTANT int[] := ARRAY[0, 3, 15, 28, 45, 70, 120];
    c_special_offsets CONSTANT int[] := ARRAY[0, 3, 15, 28, 45, 70, 120, 120];
    c_special_statuses CONSTANT text[] := ARRAY[
        'ENTREGUE', 'DESCARTADO', 'ENTREGUE', 'DESCARTADO',
        'ENTREGUE', 'ENTREGUE', 'ENTREGUE', 'DESCARTADO'
    ];
    c_special_warranty CONSTANT int[] := ARRAY[90, NULL, 90, NULL, 30, 90, 60, NULL];

    v_bmts int[];
    v_techs int[];
    v_colors int[];
    v_bmt_count int;
    v_tech_count int;
    v_color_count int;

    v_customer_ids int[] := '{}';
    v_rich_device_ids int[] := '{}';
    v_phone_seq bigint := 0;
    v_os_seq int := 0;

    i int;
    d int;
    k int;
    v_seed bigint;
    v_base text;
    v_s1 int;
    v_s2 int;
    v_d1 int;
    v_d2 int;
    v_cpf text;

    v_customer_id int;
    v_phone_id int;
    v_device_id int;
    v_os_id int;
    v_phone_count int;
    v_label text;
    v_name text;
    v_notes text;
    v_gender text;
    v_email text;
    v_phone_number text;
    v_tech_name text;

    v_bmt int;
    v_tech int;
    v_color int;
    v_group_size int;
    v_status text;
    v_entry timestamp;
    v_departure timestamp;
    v_closed_at timestamp;
    v_warranty int;
    v_dep_offset int;
BEGIN
    SELECT array_agg(id ORDER BY id) INTO v_bmts
    FROM (SELECT id FROM brands_models_types ORDER BY id LIMIT 16) s;
    SELECT array_agg(id ORDER BY id) INTO v_techs
    FROM (SELECT id FROM technicians ORDER BY id) s;
    SELECT array_agg(id ORDER BY id) INTO v_colors
    FROM (SELECT id FROM colors ORDER BY id LIMIT 8) s;

    IF COALESCE(array_length(v_bmts, 1), 0) = 0
       OR COALESCE(array_length(v_techs, 1), 0) = 0
       OR COALESCE(array_length(v_colors, 1), 0) = 0 THEN
        RAISE EXCEPTION
            'debug_rich_edge_cases: catálogo/technicians/colors vazio; aplique os SQLs base ou --qa antes do cenário';
    END IF;
    v_bmt_count := cardinality(v_bmts);
    v_tech_count := cardinality(v_techs);
    v_color_count := cardinality(v_colors);

    -- =========================================================================
    -- 1. Clientes (+56: 50 de paginação + 5 dedicados a telefones + 1 rico)
    --    CPFs sintéticos válidos (mesmo algoritmo de pagination_customers.sql) e
    --    unicidade verificada contra o que já existe no banco.
    -- =========================================================================
    FOR i IN 1..56 LOOP
        IF i <= 50 THEN
            v_name := format('Cliente Rico %s', lpad(i::text, 2, '0'));
            v_gender := CASE WHEN i % 2 = 0 THEN 'Feminino' ELSE 'Masculino' END;
            v_email := format('rico.%s@example.com', lpad(i::text, 2, '0'));
            v_notes := NULL;
            v_phone_count := 1;
        ELSIF i = 51 THEN
            v_name := 'Cliente Rico Telefone Zero';
            v_gender := 'Feminino';
            v_email := 'rico.telefone.zero@example.com';
            v_notes := 'Cliente dedicado com 0 telefones para validar estado vazio.';
            v_phone_count := 0;
        ELSIF i = 52 THEN
            v_name := 'Cliente Rico Um Telefone';
            v_gender := 'Masculino';
            v_email := 'rico.um.telefone@example.com';
            v_notes := 'Cliente dedicado com 1 telefone rotulado Principal.';
            v_phone_count := 1;
        ELSIF i = 53 THEN
            v_name := 'Cliente Rico Dois Telefones';
            v_gender := 'Feminino';
            v_email := 'rico.dois.telefones@example.com';
            v_notes := 'Cliente dedicado com 2 telefones (Principal e WhatsApp).';
            v_phone_count := 2;
        ELSIF i = 54 THEN
            v_name := 'Cliente Rico Três Telefones';
            v_gender := 'Masculino';
            v_email := 'rico.tres.telefones@example.com';
            v_notes := 'Cliente dedicado com 3 telefones (Principal, WhatsApp e Esposa).';
            v_phone_count := 3;
        ELSIF i = 55 THEN
            v_name := 'Cliente Rico Cinco Telefones';
            v_gender := 'Feminino';
            v_email := 'rico.cinco.telefones@example.com';
            v_notes := 'Cliente dedicado com 5 telefones (Principal, WhatsApp, Esposa, Trabalho e Recado).';
            v_phone_count := 5;
        ELSE
            v_name := 'Cliente Rico com Nome Excepcionalmente Longo Para Validar Truncamento, '
                || 'Quebra de Linha e Layout Responsivo na Ficha do Cliente e nos Filtros de Busca '
                || 'em Telas Desktop e Mobile';
            v_gender := 'Masculino';
            v_email := 'rico.nome.longo@example.com';
            v_notes := 'Observação longa do cliente: ' ||
                repeat('este registro sintético valida textos extensos, rolagem e quebra de linha na ficha do cliente sem depender de dados pessoais reais. ', 4);
            v_phone_count := 2;
        END IF;

        v_seed := 920000000 + i;
        LOOP
            v_base := lpad(v_seed::text, 9, '0');
            v_s1 := 0;
            FOR k IN 1..9 LOOP
                v_s1 := v_s1 + substring(v_base, k, 1)::int * (11 - k);
            END LOOP;
            v_d1 := (v_s1 * 10) % 11;
            IF v_d1 = 10 THEN v_d1 := 0; END IF;

            v_s2 := v_d1 * 2;
            FOR k IN 1..9 LOOP
                v_s2 := v_s2 + substring(v_base, k, 1)::int * (12 - k);
            END LOOP;
            v_d2 := (v_s2 * 10) % 11;
            IF v_d2 = 10 THEN v_d2 := 0; END IF;

            v_cpf := v_base || v_d1::text || v_d2::text;
            EXIT WHEN NOT EXISTS (
                SELECT 1 FROM customers c
                WHERE regexp_replace(upper(c.cpf), '[^0-9A-Z]', '', 'g') = v_cpf
            );
            v_seed := v_seed + 1000;
        END LOOP;

        INSERT INTO customers (name, cpf, gender, email, notes, created_at, updated_at)
        VALUES (
            v_name,
            v_cpf,
            v_gender,
            v_email,
            v_notes,
            NOW() - make_interval(days => 1 + (i % 30)),
            NOW() - INTERVAL '1 hour'
        )
        RETURNING id INTO v_customer_id;
        v_customer_ids := array_append(v_customer_ids, v_customer_id);

        FOR k IN 1..v_phone_count LOOP
            v_label := CASE k
                WHEN 1 THEN 'Principal'
                WHEN 2 THEN 'WhatsApp'
                WHEN 3 THEN 'Esposa'
                WHEN 4 THEN 'Trabalho'
                ELSE 'Recado'
            END;
            LOOP
                v_phone_seq := v_phone_seq + 1;
                v_phone_number := format('11950%s', lpad(v_phone_seq::text, 6, '0'));
                EXIT WHEN NOT EXISTS (
                    SELECT 1 FROM phones p
                    WHERE regexp_replace(p.number, '\D', '', 'g') = v_phone_number
                );
            END LOOP;
            INSERT INTO phones (number, alias)
            VALUES (v_phone_number, v_label)
            RETURNING id INTO v_phone_id;
            INSERT INTO customer_phones (id_customer, id_phone, is_main, alias)
            VALUES (v_customer_id, v_phone_id, k = 1, v_label);
        END LOOP;
    END LOOP;

    -- =========================================================================
    -- 2. Scroll infinito de OS + 16 grupos de aparelhos duplicados
    --    50 clientes de paginação: os 16 primeiros recebem grupos de mesmo
    --    id_customer + id_brand_model_type + color_ids (2, 3 ou 4 aparelhos),
    --    cada aparelho com OS vinculada; os demais recebem 1 aparelho + 1 OS.
    -- =========================================================================
    FOR i IN 1..50 LOOP
        v_bmt := v_bmts[1 + ((i - 1) % v_bmt_count)];
        v_color := v_colors[1 + ((i - 1) % v_color_count)];

        IF i <= 10 THEN
            v_group_size := 2;
        ELSIF i <= 14 THEN
            v_group_size := 3;
        ELSIF i <= 16 THEN
            v_group_size := 4;
        ELSE
            v_group_size := 1;
        END IF;

        FOR d IN 1..v_group_size LOOP
            v_os_seq := v_os_seq + 1;
            v_status := c_statuses[1 + ((v_os_seq - 1) % cardinality(c_statuses))];
            v_tech := v_techs[1 + ((v_os_seq - 1) % v_tech_count)];

            IF v_status IN ('ENTREGUE', 'DESCARTADO') THEN
                v_dep_offset := c_close_offsets[1 + ((v_os_seq - 1) % cardinality(c_close_offsets))];
                v_departure := NOW() - make_interval(days => v_dep_offset);
                v_entry := v_departure - INTERVAL '5 days';
                v_closed_at := v_departure;
                v_warranty := CASE
                    WHEN v_status = 'DESCARTADO' THEN NULL
                    WHEN v_dep_offset <= 30 THEN 90
                    ELSE 30
                END;
            ELSE
                v_departure := NULL;
                v_closed_at := NULL;
                v_entry := NOW() - make_interval(days => 1 + (v_os_seq % 20));
                v_warranty := 90;
            END IF;

            INSERT INTO customer_devices (
                id_customer, id_brand_model_type, color_ids, created_at, updated_at
            )
            VALUES (v_customer_ids[i], v_bmt, ARRAY[v_color], v_entry, v_entry)
            RETURNING id INTO v_device_id;

            INSERT INTO service_orders (
                id_customer_device, device_status, id_technician, entry_date, departure_date,
                problem, observation, budget, budget_fee, service_value,
                budget_fee_collected, has_urgency, is_revision,
                last_update, last_viewed_at, created_at, warranty_days, closed_at
            )
            VALUES (
                v_device_id,
                v_status,
                v_tech,
                v_entry,
                v_departure,
                format('Problema sintético #%s da massa rica de scroll infinito', v_os_seq),
                format('Observação sintética #%s (sem dados reais)', v_os_seq),
                format('Orçamento sintético #%s', v_os_seq),
                0.00,
                100.00 + (v_os_seq % 50),
                false,
                false,
                false,
                CASE WHEN v_status IN ('ENTREGUE', 'DESCARTADO') THEN v_departure
                     ELSE NOW() - make_interval(hours => 1 + (v_os_seq % 48)) END,
                CASE WHEN v_status IN ('ENTREGUE', 'DESCARTADO') THEN NULL
                     ELSE NOW() - make_interval(hours => 1 + (v_os_seq % 24)) END,
                v_entry,
                v_warranty,
                v_closed_at
            );
        END LOOP;
    END LOOP;

    -- =========================================================================
    -- 3. Filtros de data de saída: OS encerradas recentes (0, 3, 15, 28 dias)
    --    e antigas (45, 70, 120 dias), ENTREGUE e DESCARTADO, com garantia
    --    ativa (0/15) e expirada (45/70/120).
    -- =========================================================================
    FOR k IN 1..cardinality(c_special_offsets) LOOP
        v_customer_id := v_customer_ids[32 + k];
        v_dep_offset := c_special_offsets[k];
        v_status := c_special_statuses[k];
        v_warranty := c_special_warranty[k];
        v_departure := NOW() - make_interval(days => v_dep_offset);
        v_entry := v_departure - INTERVAL '7 days';
        v_closed_at := v_departure;
        v_bmt := v_bmts[1 + ((k - 1) % v_bmt_count)];
        v_color := v_colors[1 + ((k - 1) % v_color_count)];
        v_tech := v_techs[1 + ((k - 1) % v_tech_count)];
        SELECT technician_name INTO v_tech_name FROM technicians WHERE id = v_tech;

        INSERT INTO customer_devices (
            id_customer, id_brand_model_type, color_ids, created_at, updated_at
        )
        VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
        RETURNING id INTO v_device_id;

        INSERT INTO service_orders (
            id_customer_device, device_status, id_technician, entry_date, departure_date,
            problem, observation, budget, budget_fee, service_value,
            budget_fee_collected, has_urgency, is_revision,
            last_update, last_viewed_at, created_at, warranty_days, closed_at
        )
        VALUES (
            v_device_id,
            v_status,
            v_tech,
            v_entry,
            v_departure,
            format('OS encerrada há %s dia(s) — caso de borda de filtro de saída', v_dep_offset),
            format('Saída relativa a NOW() em %s dia(s); garantia=%s', v_dep_offset, COALESCE(v_warranty::text, 'nenhuma')),
            format('Orçamento de OS encerrada #%s', k),
            0.00,
            150.00 + (k * 10),
            false,
            false,
            false,
            v_departure,
            NULL,
            v_entry,
            v_warranty,
            v_closed_at
        )
        RETURNING id INTO v_os_id;

        INSERT INTO service_order_history (
            id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
        )
        VALUES
            (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech),
            (v_os_id, v_departure, 'device_status',
             CASE WHEN v_status = 'DESCARTADO' THEN 'AGUARDANDO' ELSE 'PRONTO' END,
             v_status, v_departure, v_tech);
    END LOOP;

    -- =========================================================================
    -- 4. Alertas NEEDS_ATTENTION: urgência apenas, revisão apenas e ambos.
    -- =========================================================================
    FOR k IN 1..3 LOOP
        v_customer_id := v_customer_ids[40 + k];
        v_status := (ARRAY['EM_ANDAMENTO', 'APROVADO', 'EM_ANDAMENTO'])[k];
        v_entry := NOW() - make_interval(days => 4 + k);
        v_bmt := v_bmts[1 + ((k - 1) % v_bmt_count)];
        v_color := v_colors[1 + ((k - 1) % v_color_count)];
        v_tech := v_techs[1 + ((k - 1) % v_tech_count)];

        INSERT INTO customer_devices (
            id_customer, id_brand_model_type, color_ids, created_at, updated_at
        )
        VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
        RETURNING id INTO v_device_id;

        INSERT INTO service_orders (
            id_customer_device, device_status, id_technician, entry_date, departure_date,
            problem, observation, budget, budget_fee, service_value,
            budget_fee_collected, has_urgency, is_revision,
            last_update, last_viewed_at, created_at, warranty_days, closed_at
        )
        VALUES (
            v_device_id,
            v_status,
            v_tech,
            v_entry,
            NULL,
            CASE k
                WHEN 1 THEN 'OS aberta urgente (has_urgency=true, is_revision=false)'
                WHEN 2 THEN 'OS aberta em revisão (has_urgency=false, is_revision=true)'
                ELSE 'OS aberta urgente e em revisão (ambas as flags true)'
            END,
            'Cenário dedicado ao filtro alert=NEEDS_ATTENTION',
            'Orçamento sintético de alerta operacional',
            0.00,
            180.00,
            false,
            (ARRAY[true, false, true])[k],
            (ARRAY[false, true, true])[k],
            NOW() - INTERVAL '3 hours',
            NOW() - INTERVAL '1 hour',
            v_entry,
            90,
            NULL
        )
        RETURNING id INTO v_os_id;

        INSERT INTO service_order_history (
            id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
        )
        VALUES (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech);
    END LOOP;

    -- =========================================================================
    -- 5. OS aberta em PRONTO (aguardando retirada) com contato antigo.
    -- =========================================================================
    v_customer_id := v_customer_ids[44];
    v_entry := NOW() - INTERVAL '12 days';
    v_bmt := v_bmts[1];
    v_color := v_colors[1];
    v_tech := v_techs[1];
    INSERT INTO customer_devices (
        id_customer, id_brand_model_type, color_ids, created_at, updated_at
    )
    VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
    RETURNING id INTO v_device_id;

    INSERT INTO service_orders (
        id_customer_device, device_status, id_technician, entry_date, departure_date,
        problem, observation, budget, budget_fee, service_value,
        budget_fee_collected, has_urgency, is_revision,
        last_update, last_viewed_at, created_at, warranty_days, closed_at
    )
    VALUES (
        v_device_id, 'PRONTO', v_tech, v_entry, NULL,
        'OS pronta aguardando retirada (alerta READY_AWAITING_PICKUP)',
        'Histórico com transição para PRONTO há mais de 7 dias',
        'Orçamento sintético de retirada', 0.00, 220.00,
        false, false, false,
        NOW() - INTERVAL '10 days', NULL, v_entry, 90, NULL
    )
    RETURNING id INTO v_os_id;

    INSERT INTO service_order_history (
        id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
    )
    VALUES
        (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech),
        (v_os_id, NOW() - INTERVAL '10 days', 'device_status', 'APROVADO', 'PRONTO',
         NOW() - INTERVAL '10 days', v_tech);

    SELECT cp.id_phone INTO v_phone_id
    FROM customer_phones cp
    WHERE cp.id_customer = v_customer_id AND cp.is_main
    LIMIT 1;
    SELECT number INTO v_phone_number FROM phones WHERE id = v_phone_id;

    INSERT INTO customer_contact (
        id_service_order, id_technician, phone, device_status, type,
        has_made_contact, last_contact, conversation, phone_id
    )
    VALUES (
        v_os_id, v_tech, v_phone_number, 'PRONTO', 'ligacao',
        true, NOW() - INTERVAL '9 days', 'Contato antigo sobre retirada', v_phone_id
    );

    -- =========================================================================
    -- 6. OS aberta sem contato recente (AGUARDANDO, sem registros de contato).
    -- =========================================================================
    v_customer_id := v_customer_ids[45];
    v_entry := NOW() - INTERVAL '15 days';
    v_bmt := v_bmts[2];
    v_color := v_colors[2];
    v_tech := v_techs[2];
    INSERT INTO customer_devices (
        id_customer, id_brand_model_type, color_ids, created_at, updated_at
    )
    VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
    RETURNING id INTO v_device_id;

    INSERT INTO service_orders (
        id_customer_device, device_status, id_technician, entry_date, departure_date,
        problem, observation, budget, budget_fee, service_value,
        budget_fee_collected, has_urgency, is_revision,
        last_update, last_viewed_at, created_at, warranty_days, closed_at
    )
    VALUES (
        v_device_id, 'AGUARDANDO', v_tech, v_entry, NULL,
        'OS aguardando sem contato recente (alerta WITHOUT_CONTACT)',
        'Nenhum customer_contact cadastrado; entry_date antiga',
        'Orçamento sintético sem contato', 0.00, 190.00,
        false, false, false,
        NOW() - INTERVAL '14 days', NULL, v_entry, 90, NULL
    )
    RETURNING id INTO v_os_id;

    INSERT INTO service_order_history (
        id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
    )
    VALUES
        (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech),
        (v_os_id, NOW() - INTERVAL '14 days', 'device_status', 'NOVO', 'AGUARDANDO',
         NOW() - INTERVAL '14 days', v_tech);

    -- =========================================================================
    -- 7. OS aberta simulando undoClose: status aberto, departure_date NULL,
    --    mas histórico anterior com new_value='ENTREGUE' (não pode entrar em
    --    "Encerradas em 30 dias").
    -- =========================================================================
    v_customer_id := v_customer_ids[46];
    v_entry := NOW() - INTERVAL '20 days';
    v_bmt := v_bmts[3];
    v_color := v_colors[3];
    v_tech := v_techs[3];
    INSERT INTO customer_devices (
        id_customer, id_brand_model_type, color_ids, created_at, updated_at
    )
    VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
    RETURNING id INTO v_device_id;

    INSERT INTO service_orders (
        id_customer_device, device_status, id_technician, entry_date, departure_date,
        problem, observation, budget, budget_fee, service_value,
        budget_fee_collected, has_urgency, is_revision,
        last_update, last_viewed_at, created_at, warranty_days, closed_at
    )
    VALUES (
        v_device_id, 'EM_ANDAMENTO', v_tech, v_entry, NULL,
        'OS reaberta após encerramento indevido (simulação de undoClose)',
        'Histórico contém ENTREGUE anterior, mas OS segue aberta sem departure_date',
        'Orçamento sintético de reabertura', 0.00, 310.00,
        false, false, false,
        NOW() - INTERVAL '1 day', NOW() - INTERVAL '2 hours', v_entry, 90, NULL
    )
    RETURNING id INTO v_os_id;

    INSERT INTO service_order_history (
        id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
    )
    VALUES
        (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech),
        (v_os_id, NOW() - INTERVAL '12 days', 'device_status', 'NOVO', 'EM_ANDAMENTO',
         NOW() - INTERVAL '12 days', v_tech),
        (v_os_id, NOW() - INTERVAL '10 days', 'device_status', 'PRONTO', 'ENTREGUE',
         NOW() - INTERVAL '10 days', v_tech),
        (v_os_id, NOW() - INTERVAL '2 days', 'device_status', 'ENTREGUE', 'EM_ANDAMENTO',
         NOW() - INTERVAL '2 days', v_tech);

    -- =========================================================================
    -- 8. OS aberta com taxa de orçamento coletada (budget_fee > 0,
    --    budget_fee_collected = true e pagamento categoria taxa_orcamento).
    -- =========================================================================
    v_customer_id := v_customer_ids[47];
    v_entry := NOW() - INTERVAL '6 days';
    v_bmt := v_bmts[4];
    v_color := v_colors[4];
    v_tech := v_techs[1];
    SELECT technician_name INTO v_tech_name FROM technicians WHERE id = v_tech;
    INSERT INTO customer_devices (
        id_customer, id_brand_model_type, color_ids, created_at, updated_at
    )
    VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
    RETURNING id INTO v_device_id;

    INSERT INTO service_orders (
        id_customer_device, device_status, id_technician, entry_date, departure_date,
        problem, observation, budget, budget_fee, service_value,
        budget_fee_collected, has_urgency, is_revision,
        last_update, last_viewed_at, created_at, warranty_days, closed_at
    )
    VALUES (
        v_device_id, 'APROVADO', v_tech, v_entry, NULL,
        'OS com taxa de orçamento coletada',
        'Taxa de orçamento paga via PIX',
        'Substituição de tela + revisão geral', 75.50, 250.00,
        true, false, false,
        NOW() - INTERVAL '5 days', NOW() - INTERVAL '4 days', v_entry, 90, NULL
    )
    RETURNING id INTO v_os_id;

    INSERT INTO payments (
        id_service_order, payment_date, payment_type, payment_value, category, received_by
    )
    VALUES (
        v_os_id, NOW() - INTERVAL '5 days', 'pix', 75.50, 'taxa_orcamento', v_tech_name
    );

    INSERT INTO service_order_history (
        id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
    )
    VALUES
        (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech),
        (v_os_id, NOW() - INTERVAL '5 days', 'device_status', 'NOVO', 'APROVADO',
         NOW() - INTERVAL '5 days', v_tech);

    -- =========================================================================
    -- 9. OS com problema/orçamento/observação muito longos, múltiplos
    --    pagamentos, contatos e entradas de histórico.
    -- =========================================================================
    v_customer_id := v_customer_ids[48];
    v_entry := NOW() - INTERVAL '8 days';
    v_bmt := v_bmts[5];
    v_color := v_colors[5];
    v_tech := v_techs[2];
    SELECT technician_name INTO v_tech_name FROM technicians WHERE id = v_tech;
    INSERT INTO customer_devices (
        id_customer, id_brand_model_type, color_ids, created_at, updated_at
    )
    VALUES (v_customer_id, v_bmt, ARRAY[v_color], v_entry, v_entry)
    RETURNING id INTO v_device_id;

    INSERT INTO service_orders (
        id_customer_device, device_status, id_technician, entry_date, departure_date,
        problem, observation, budget, budget_fee, service_value,
        budget_fee_collected, has_urgency, is_revision,
        last_update, last_viewed_at, created_at, warranty_days, closed_at
    )
    VALUES (
        v_device_id, 'APROVADO', v_tech, v_entry, NULL,
        repeat('Problema técnico complexo com descrição muito longa para validar quebra de linha, rolagem e edição mobile na tela de detalhes da OS. ', 7),
        repeat('Observação interna muito longa para validar rolagem, edição mobile e persistência de textos extensos. ', 10),
        repeat('Orçamento detalhado com peças, mão de obra, prazos e condições especiais. ', 8),
        60.00, 550.00,
        true, false, false,
        NOW() - INTERVAL '1 hour', NOW() - INTERVAL '2 hours', v_entry, 90, NULL
    )
    RETURNING id INTO v_os_id;

    INSERT INTO payments (
        id_service_order, payment_date, payment_type, payment_value, category, received_by
    )
    VALUES
        (v_os_id, NOW() - INTERVAL '7 days', 'pix', 60.00, 'taxa_orcamento', v_tech_name),
        (v_os_id, NOW() - INTERVAL '4 days', 'credito', 200.00, 'servicos', v_tech_name),
        (v_os_id, NOW() - INTERVAL '1 day', 'dinheiro', 120.00, 'servicos', v_tech_name);

    SELECT cp.id_phone INTO v_phone_id
    FROM customer_phones cp
    WHERE cp.id_customer = v_customer_id AND cp.is_main
    LIMIT 1;
    SELECT number INTO v_phone_number FROM phones WHERE id = v_phone_id;

    INSERT INTO customer_contact (
        id_service_order, id_technician, phone, device_status, type,
        has_made_contact, last_contact, conversation, phone_id
    )
    VALUES
        (v_os_id, v_tech, v_phone_number, 'APROVADO', 'ligacao',
         false, NOW() - INTERVAL '6 days',
         'Tentativa de contato sobre orçamento com texto longo para validar truncamento na timeline.', v_phone_id),
        (v_os_id, v_tech, v_phone_number, 'APROVADO', 'whatsapp',
         true, NOW() - INTERVAL '3 days',
         'Cliente respondeu no WhatsApp pedindo detalhamento dos itens do orçamento.', v_phone_id),
        (v_os_id, v_tech, v_phone_number, 'APROVADO', 'mensagem',
         true, NOW() - INTERVAL '2 hours',
         'Mensagem automática de aprovação registrada para histórico.', v_phone_id);

    INSERT INTO service_order_history (
        id_service_order, history_date, field_name, old_value, new_value, updated_at, id_technician
    )
    VALUES
        (v_os_id, v_entry, 'device_status', '', 'NOVO', v_entry, v_tech),
        (v_os_id, NOW() - INTERVAL '7 days', 'device_status', 'NOVO', 'AGUARDANDO',
         NOW() - INTERVAL '7 days', v_tech),
        (v_os_id, NOW() - INTERVAL '6 days', 'urgency', 'false', 'true',
         NOW() - INTERVAL '6 days', v_tech),
        (v_os_id, NOW() - INTERVAL '5 days', 'device_status', 'AGUARDANDO', 'APROVADO',
         NOW() - INTERVAL '5 days', v_tech);

    -- =========================================================================
    -- 10. Cliente com nome/observação longos, 6 aparelhos e 10 OS
    --     (1 aberta + 9 encerradas, distribuídas nos 6 aparelhos).
    -- =========================================================================
    v_customer_id := v_customer_ids[56];
    FOR d IN 1..6 LOOP
        v_entry := NOW() - make_interval(days => 60 + d);
        v_bmt := v_bmts[1 + ((d - 1) % v_bmt_count)];
        v_color := v_colors[1 + ((d - 1) % v_color_count)];
        INSERT INTO customer_devices (
            id_customer, id_brand_model_type, color_ids, serial_number, label,
            physical_notes, created_at, updated_at
        )
        VALUES (
            v_customer_id,
            v_bmt,
            ARRAY[v_color],
            format('RICO-SERIAL-%s', d),
            format('Aparelho Rico %s', d),
            repeat('Nota física longa do aparelho para validar exibição. ', 2),
            v_entry,
            v_entry
        )
        RETURNING id INTO v_device_id;
        v_rich_device_ids := array_append(v_rich_device_ids, v_device_id);
    END LOOP;

    v_tech := v_techs[1];
    v_status := 'EM_ANDAMENTO';
    v_entry := NOW() - INTERVAL '5 days';
    INSERT INTO service_orders (
        id_customer_device, device_status, id_technician, entry_date, departure_date,
        problem, observation, budget, budget_fee, service_value,
        budget_fee_collected, has_urgency, is_revision,
        last_update, last_viewed_at, created_at, warranty_days, closed_at
    )
    VALUES (
        v_rich_device_ids[1], v_status, v_tech, v_entry, NULL,
        'OS aberta do cliente rico com 6 aparelhos e 10 OS',
        'Aparelho 1 com OS aberta; demais ordens encerradas',
        'Orçamento sintético do cliente rico', 0.00, 300.00,
        false, false, false,
        NOW() - INTERVAL '1 day', NOW() - INTERVAL '2 hours', v_entry, 90, NULL
    );

    FOR k IN 1..9 LOOP
        v_device_id := v_rich_device_ids[1 + ((k - 1) % cardinality(v_rich_device_ids))];
        v_status := CASE WHEN k % 2 = 0 THEN 'ENTREGUE' ELSE 'DESCARTADO' END;
        v_dep_offset := 5 + (k * 3);
        v_departure := NOW() - make_interval(days => v_dep_offset);
        v_entry := v_departure - INTERVAL '4 days';
        v_closed_at := v_departure;
        v_warranty := CASE
            WHEN v_status = 'DESCARTADO' THEN NULL
            WHEN v_dep_offset <= 30 THEN 90
            ELSE 30
        END;
        v_tech := v_techs[1 + ((k - 1) % v_tech_count)];

        INSERT INTO service_orders (
            id_customer_device, device_status, id_technician, entry_date, departure_date,
            problem, observation, budget, budget_fee, service_value,
            budget_fee_collected, has_urgency, is_revision,
            last_update, last_viewed_at, created_at, warranty_days, closed_at
        )
        VALUES (
            v_device_id, v_status, v_tech, v_entry, v_departure,
            format('OS encerrada #%s do cliente rico', k),
            'Histórico de múltiplas OS no mesmo cliente/aparelho',
            'Orçamento sintético de OS encerrada', 0.00, 120.00 + (k * 15),
            false, false, false,
            v_departure, NULL, v_entry, v_warranty, v_closed_at
        );
    END LOOP;
END $$;

SELECT setval(pg_get_serial_sequence('customers', 'id'), COALESCE((SELECT MAX(id) FROM customers), 1), true);
SELECT setval(pg_get_serial_sequence('phones', 'id'), COALESCE((SELECT MAX(id) FROM phones), 1), true);
SELECT setval(pg_get_serial_sequence('customer_devices', 'id'), COALESCE((SELECT MAX(id) FROM customer_devices), 1), true);
SELECT setval(pg_get_serial_sequence('service_orders', 'id'), COALESCE((SELECT MAX(id) FROM service_orders), 1), true);
SELECT setval(pg_get_serial_sequence('payments', 'id'), COALESCE((SELECT MAX(id) FROM payments), 1), true);
SELECT setval(pg_get_serial_sequence('customer_contact', 'id'), COALESCE((SELECT MAX(id) FROM customer_contact), 1), true);
SELECT setval(pg_get_serial_sequence('service_order_history', 'id'), COALESCE((SELECT MAX(id) FROM service_order_history), 1), true);

COMMIT;
