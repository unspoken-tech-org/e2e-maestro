-- scenarios/v20_customer_devices_expand.sql
-- Delta de cenário (Cenário A) para compatibilizar a massa base V19 (03_devices.sql)
-- com as regras de backfill da migration V20 (Feature 24 — Fase 1 / W2-B1).
-- O trigger trg_devices_fill_customer_device já cria os registros 1:1 em customer_devices
-- durante a carga de 03_devices.sql; este delta alinha warranty_days e closed_at.

BEGIN;

UPDATE devices
SET warranty_days = NULL
WHERE device_status IN ('NAO_APROVADO', 'DESCARTADO');

UPDATE devices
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
