#!/usr/bin/env bash
# Cria (de forma idempotente) uma database extra no Postgres E2E já em execução,
# para isolar workers em paralelo (ex.: workshop_db_w2) sem derrubar o container
# e sem tocar na database principal (E2E_DB_NAME, default workshop_db).
#
# Uso: bash e2e-maestro/scripts/db-create-worker.sh <db_name>
# Ex.: bash e2e-maestro/scripts/db-create-worker.sh workshop_db_w2
#
# Nunca faz DROP/TRUNCATE: se a database já existe, apenas informa e sai com 0.
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

# Conexão de manutenção: CREATE DATABASE não pode rodar conectado à própria
# database que está sendo criada, então usamos `postgres` (mesmo host/porta/usuário
# de scripts/sql.sh via e2e_psql, mudando apenas o -d).
ADMIN_DB="${E2E_DB_ADMIN_NAME:-postgres}"

usage() {
  cat >&2 <<'EOF'
Uso: bash e2e-maestro/scripts/db-create-worker.sh <db_name>

Cria a database <db_name> no Postgres E2E em execução (idempotente; nunca remove
nem altera a database principal). Depois use E2E_DB_NAME=<db_name> nos scripts.

Variáveis: E2E_DB_HOST/E2E_DB_PORT/E2E_DB_USER/E2E_DB_PASSWORD (lib.sh/.env),
           E2E_DB_ADMIN_NAME (database de manutenção, default postgres).
EOF
  exit 2
}

[[ $# -ge 1 ]] || usage
case "$1" in
  -h|--help) usage ;;
esac
[[ $# -eq 1 ]] || usage

DB_NAME="$1"
if [[ ! "$DB_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || [[ ${#DB_NAME} -gt 63 ]]; then
  echo "[db-create-worker] ERRO: nome inválido '$DB_NAME' (use [A-Za-z_][A-Za-z0-9_]*, até 63 caracteres)." >&2
  exit 2
fi

admin_psql() {
  PGPASSWORD="$E2E_DB_PASSWORD" psql \
    -h "$E2E_DB_HOST" \
    -p "$E2E_DB_PORT" \
    -U "$E2E_DB_USER" \
    -d "$ADMIN_DB" \
    -v ON_ERROR_STOP=1 \
    "$@"
}

if ! admin_psql -tAc 'SELECT 1' >/dev/null 2>&1; then
  echo "[db-create-worker] ERRO: Postgres E2E inacessível em $E2E_DB_HOST:$E2E_DB_PORT (database '$ADMIN_DB')." >&2
  echo "[db-create-worker]       Suba o container primeiro: bash e2e-maestro/scripts/db-up.sh" >&2
  exit 1
fi

exists="$(admin_psql -tAc "SELECT 1 FROM pg_database WHERE datname = '$DB_NAME'")"
if [[ "$exists" == "1" ]]; then
  echo "[db-create-worker] database '$DB_NAME' já existe na porta $E2E_DB_PORT — nada a fazer."
else
  admin_psql -c "CREATE DATABASE \"$DB_NAME\"" >/dev/null
  echo "[db-create-worker] database '$DB_NAME' criada na porta $E2E_DB_PORT."
fi

echo "[db-create-worker] para usar este banco: E2E_DB_NAME=$DB_NAME E2E_RUNS_DIR=.runs/<worker> bash e2e-maestro/scripts/api-start.sh"
