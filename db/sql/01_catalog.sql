-- 01_catalog.sql
-- Catálogo base sintético (compatível com v1.28.0 / V19).
-- Nota: name_key em types, brands e models é GENERATED ALWAYS AS (...) STORED (V18),
-- portanto não deve ser informado no INSERT.

BEGIN;

INSERT INTO technicians (id, technician_name, number) VALUES
    (1, 'Carlos Silva', '11988881111'),
    (2, 'Mariana Souza', '11988882222'),
    (3, 'Roberto Almeida', '11988883333');

INSERT INTO types (id, type) VALUES
    (1, 'Celular'),
    (2, 'Notebook'),
    (3, 'Tablet'),
    (4, 'Console');

INSERT INTO brands (id, brand) VALUES
    (1, 'Samsung'),
    (2, 'Apple'),
    (3, 'Dell'),
    (4, 'Lenovo'),
    (5, 'Sony');

INSERT INTO models (id, model) VALUES
    (1, 'Galaxy S23'),
    (2, 'iPhone 14'),
    (3, 'Inspiron 15'),
    (4, 'iPad Air'),
    (5, 'PlayStation 5'),
    (6, 'ThinkPad T14');

INSERT INTO brands_models_types (id, id_brand, id_model, id_type) VALUES
    (1, 1, 1, 1), -- Samsung Galaxy S23 (Celular)
    (2, 2, 2, 1), -- Apple iPhone 14 (Celular)
    (3, 3, 3, 2), -- Dell Inspiron 15 (Notebook)
    (4, 2, 4, 3), -- Apple iPad Air (Tablet)
    (5, 5, 5, 4), -- Sony PlayStation 5 (Console)
    (6, 4, 6, 2); -- Lenovo ThinkPad T14 (Notebook)

INSERT INTO colors (id, color) VALUES
    (1, 'Preto'),
    (2, 'Branco'),
    (3, 'Prata'),
    (4, 'Azul'),
    (5, 'Vermelho');

SELECT setval(pg_get_serial_sequence('technicians', 'id'), COALESCE((SELECT MAX(id) FROM technicians), 1), true);
SELECT setval(pg_get_serial_sequence('types', 'id'), COALESCE((SELECT MAX(id) FROM types), 1), true);
SELECT setval(pg_get_serial_sequence('brands', 'id'), COALESCE((SELECT MAX(id) FROM brands), 1), true);
SELECT setval(pg_get_serial_sequence('models', 'id'), COALESCE((SELECT MAX(id) FROM models), 1), true);
SELECT setval(pg_get_serial_sequence('brands_models_types', 'id'), COALESCE((SELECT MAX(id) FROM brands_models_types), 1), true);
SELECT setval(pg_get_serial_sequence('colors', 'id'), COALESCE((SELECT MAX(id) FROM colors), 1), true);

COMMIT;
