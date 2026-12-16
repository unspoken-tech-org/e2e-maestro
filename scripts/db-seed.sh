#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

DO_RESET=false
DO_QA=false
SCENARIOS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --reset)
      DO_RESET=true
      shift
      ;;
    --qa)
      DO_QA=true
      shift
      ;;
    -h|--help)
      cat <<'EOF'
Uso: bash workshop-e2e-stack/scripts/db-seed.sh [--reset] [--qa] [cenario.sql ...]

Aplica os SQLs base (db/sql/00_*.sql .. 99_*.sql) compatíveis com db/metadata.env
e, opcionalmente, aplica SQLs adicionais de cenário (caminho absoluto, relativo ao CWD,
ou relativo a workshop-e2e-stack/db/sql/).

Opções:
  --reset   Executa db-reset.sh (TRUNCATE) antes de semear os dados base.
  --qa      Usa o seed de QA ($API_DIR/scripts/sql/qa_seed_data.sql) junto com
            db/sql/00_auth.sql, em vez dos SQLs base 01_catalog.sql,
            02_customers.sql e 03_devices.sql. Cenários passados depois são
            aplicados normalmente sobre o seed de QA.
EOF
      exit 0
      ;;
    *)
      SCENARIOS+=("$1")
      shift
      ;;
  esac
done

METADATA_FILE="$E2E_ROOT/db/metadata.env"
if [[ ! -f "$METADATA_FILE" ]]; then
  echo "[db-seed] ERRO: $METADATA_FILE não encontrado." >&2
  exit 1
fi
# shellcheck source=/dev/null
source "$METADATA_FILE"

QA_SEED=""
if [[ "$DO_QA" == "true" ]]; then
  QA_SEED="${API_DIR:-}/scripts/sql/qa_seed_data.sql"
  if [[ -z "${API_DIR:-}" || ! -f "$QA_SEED" ]]; then
    echo "[db-seed] ERRO: --qa exige o seed de QA em ${API_DIR:-<API_DIR vazio>}/scripts/sql/qa_seed_data.sql, mas o arquivo não foi encontrado." >&2
    echo "[db-seed]       Verifique API_DIR no ambiente ou em workshop-e2e-stack/.env." >&2
    exit 1
  fi
fi

# Confere se o Flyway já rodou no banco
HAS_FLYWAY=$(e2e_psql -tAc "SELECT to_regclass('public.flyway_schema_history') IS NOT NULL;")
if [[ "$HAS_FLYWAY" != "t" ]]; then
  echo "[db-seed] ERRO: tabela flyway_schema_history não encontrada." >&2
  echo "[db-seed] Inicie a API primeiro (bash workshop-e2e-stack/scripts/api-start.sh) para que o Flyway crie o schema." >&2
  exit 1
fi

DB_MIGRATION=$(e2e_psql -tAc "SELECT COALESCE((SELECT version FROM flyway_schema_history WHERE success = true AND version IS NOT NULL ORDER BY installed_rank DESC LIMIT 1), '0');")
if [[ "$DB_MIGRATION" != "$LAST_MIGRATION" ]]; then
  echo "[db-seed] AVISO: schema do banco está na migration V${DB_MIGRATION}, mas os SQLs base espelham ${PROD_TAG} (V${LAST_MIGRATION})." >&2
  echo "[db-seed]        Se estiver testando uma branch com novas migrations, consulte docs/data-strategy.md." >&2
fi

if [[ "$DO_RESET" == "true" ]]; then
  bash "$E2E_ROOT/scripts/db-reset.sh"
  rm -f "$RUNS_DIR"/scenario-*.env "$RUNS_DIR"/scenario-api-token  # ids de massa por cenário ficam obsoletos
else
  HAS_DATA=$(e2e_psql -tAc "SELECT EXISTS (SELECT 1 FROM types LIMIT 1) OR EXISTS (SELECT 1 FROM customers LIMIT 1);")
  if [[ "$HAS_DATA" == "t" ]]; then
    echo "[db-seed] ERRO: o banco já possui dados semeados. Rode novamente com --reset para evitar conflito de PK:" >&2
    echo "[db-seed]       bash workshop-e2e-stack/scripts/db-seed.sh --reset" >&2
    exit 1
  fi
fi

if [[ "$DO_QA" == "true" ]]; then
  AUTH_SQL="$E2E_ROOT/db/sql/00_auth.sql"
  if [[ ! -f "$AUTH_SQL" ]]; then
    echo "[db-seed] ERRO: $AUTH_SQL não encontrado para o modo --qa." >&2
    exit 1
  fi
  BASE_SQLS=("$AUTH_SQL" "$QA_SEED")
else
  shopt -s nullglob
  BASE_SQLS=("$E2E_ROOT"/db/sql/[0-9][0-9]_*.sql)
  shopt -u nullglob
fi

if [[ ${#BASE_SQLS[@]} -eq 0 ]]; then
  echo "[db-seed] ERRO: nenhum SQL base encontrado em $E2E_ROOT/db/sql/." >&2
  exit 1
fi

# Um único `psql --single-transaction` com base + templates + cenários: 1 conexão
# em vez de 1 por arquivo, e tudo ou nada (falhou no meio, o banco volta ao
# estado anterior). Os arquivos já trazem BEGIN/COMMIT próprios; as linhas são
# removidas para a transação externa ser a única e o COMMIT não vazar no meio.
SEED_FILE="$(mktemp)"
trap 'rm -f "$SEED_FILE"' EXIT
strip_tx() { sed -E '/^[[:space:]]*(BEGIN|COMMIT);[[:space:]]*$/d' "$1"; }

# O dump qa_seed_data.sql referencia migration_marker(id=1) em alguns pagamentos
# históricos da V11; como o --reset trunca todas as tabelas de negócio (inclusive
# migration_marker), recria o marcador antes de aplicar o dump no modo --qa.
if [[ "$DO_QA" == "true" ]] && [[ "$(e2e_psql -tAc "SELECT to_regclass('public.migration_marker') IS NOT NULL;")" == "t" ]]; then
  cat >>"$SEED_FILE" <<'SQL'

-- marcador referenciado por pagamentos históricos do qa_seed_data.sql (--qa)
INSERT INTO migration_marker (id, migration_name, description)
OVERRIDING SYSTEM VALUE
VALUES (1, 'V11__14_06_2026_migrate_budget_fee',
        'Marcador de compatibilidade do seed de QA (--qa)')
ON CONFLICT (id) DO NOTHING;
SELECT setval(pg_get_serial_sequence('migration_marker', 'id'),
              COALESCE((SELECT MAX(id) FROM migration_marker), 1), true);
SQL
fi

for sql_file in "${BASE_SQLS[@]}"; do
  echo "[db-seed] aplicando $(basename "$sql_file")..."
  printf -- '-- %s\n' "$(basename "$sql_file")" >>"$SEED_FILE"
  strip_tx "$sql_file" >>"$SEED_FILE"
done

# Templates de notificação: o `--reset` trunca a tabela, cujo seed vive na
# migration V24 (fora dos SQLs base que espelham a V19). Reinsere os 2 padrões
# DESABILITADOS (WORKS-24) para os grupos fora do `ocom` não receberem 404 ao
# consultar `SERVICE_ORDER_CREATED/READY`; o cenário do ocom habilita os seus.
if [[ "$(e2e_psql -tAc "SELECT to_regclass('public.notification_templates') IS NOT NULL;")" == "t" ]]; then
  cat >>"$SEED_FILE" <<'SQL'

-- templates de notificação (V24)
INSERT INTO notification_templates ("key", body, enabled)
VALUES
    ('SERVICE_ORDER_CREATED',
     'Olá {cliente}, recebemos seu {aparelho} (OS #{os}). Assim que houver novidade, avisaremos por aqui!',
     false),
    ('SERVICE_ORDER_READY',
     'Olá {cliente}, seu {aparelho} (OS #{os}) está pronto para retirada! Valor: {valor}.',
     false)
ON CONFLICT ("key") DO NOTHING;
SQL
  echo "[db-seed] templates de notificação re-semeados (enabled=false)."
fi

for scenario in "${SCENARIOS[@]}"; do
  resolved=""
  if [[ -f "$scenario" ]]; then
    resolved="$scenario"
  elif [[ -f "$E2E_ROOT/db/sql/$scenario" ]]; then
    resolved="$E2E_ROOT/db/sql/$scenario"
  elif [[ -f "$E2E_ROOT/db/sql/scenarios/$scenario" ]]; then
    resolved="$E2E_ROOT/db/sql/scenarios/$scenario"
  else
    echo "[db-seed] ERRO: arquivo de cenário não encontrado: $scenario" >&2
    exit 1
  fi
  echo "[db-seed] aplicando cenário $(basename "$resolved")..."
  printf -- '-- %s\n' "$(basename "$resolved")" >>"$SEED_FILE"
  strip_tx "$resolved" >>"$SEED_FILE"
done

SEED_START=$(date +%s)
e2e_psql -q --single-transaction -f "$SEED_FILE" >/dev/null
echo "[db-seed] aplicado em $(( $(date +%s) - SEED_START ))s (transação única)."

echo "[db-seed] concluído (schema V${DB_MIGRATION}, base ${PROD_TAG}/V${LAST_MIGRATION})."
