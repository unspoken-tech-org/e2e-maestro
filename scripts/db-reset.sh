#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

e2e_psql -q <<'SQL'
DO $$
DECLARE
  tbls text;
BEGIN
  SELECT string_agg(format('%I.%I', schemaname, tablename), ', ')
  INTO tbls
  FROM pg_tables
  WHERE schemaname = 'public'
    AND tablename <> 'flyway_schema_history';

  IF tbls IS NOT NULL THEN
    EXECUTE 'TRUNCATE TABLE ' || tbls || ' RESTART IDENTITY CASCADE';
  END IF;
END $$;
SQL

echo "[db] Reset rápido concluído (flyway_schema_history preservado)."
