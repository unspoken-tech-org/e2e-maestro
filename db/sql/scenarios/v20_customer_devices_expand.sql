-- scenarios/v20_customer_devices_expand.sql
-- Delta de cenário (Cenário A) que replica, na massa base (03_devices.sql), as regras de backfill
-- da migration V20 (Feature 24 — Fase 1 / W2-B1) que continuam vivas depois da V26:
--   * OS em NAO_APROVADO/DESCARTADO ficam sem garantia (warranty_days NULL);
--   * OS encerradas (ENTREGUE/DESCARTADO) recebem closed_at = departure_date;
--   * a sequence de customer_devices fica alinhada com o maior id já gravado.
-- O que saiu junto com a V26 (e hoje é responsabilidade da própria massa base) é apenas a
-- criação do aparelho físico pela OS: o trigger trg_devices_fill_customer_device foi removido e
-- 03_devices.sql já insere customer_devices + service_orders.id_customer_device explicitamente.

BEGIN;

UPDATE service_orders
SET warranty_days = NULL
WHERE device_status IN ('NAO_APROVADO', 'DESCARTADO');

UPDATE service_orders
SET closed_at = departure_date
WHERE device_status IN ('ENTREGUE', 'DESCARTADO')
  AND departure_date IS NOT NULL
  AND closed_at IS NULL;

SELECT setval(
    pg_get_serial_sequence('customer_devices', 'id'),
    COALESCE((SELECT MAX(id) FROM customer_devices), 1),
    (SELECT COUNT(*) > 0 FROM customer_devices)
);

COMMIT;
