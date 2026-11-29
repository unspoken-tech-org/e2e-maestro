#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() {
  cat <<'EOF'
Uso:
  sql.sh --schema <tabela>     Mostra colunas, tipos e constraints da tabela
  sql.sh --tables              Lista tabelas do schema public
  sql.sh -f <arquivo.sql>      Executa arquivo SQL no banco E2E
  sql.sh "<query SQL>"         Executa query inline no banco E2E
EOF
  exit 1
}

[[ $# -ge 1 ]] || usage

case "$1" in
  --schema)
    [[ $# -eq 2 ]] || usage
    e2e_psql -c "\d+ public.$2"
    ;;
  --tables)
    e2e_psql -c "\dt public.*"
    ;;
  -f)
    [[ $# -eq 2 ]] || usage
    e2e_psql -f "$2"
    ;;
  *)
    e2e_psql -c "$1"
    ;;
esac
