#!/usr/bin/env bash
# Teste offline das chaves sintéticas do E2E (WORKS-160): o hash em
# db/sql/00_auth.sql tem que ser o SHA-256 (hex minúsculo, sem newline) da chave
# correspondente em .env.example, na linha certa de api_keys (1 admin,
# 2 service bound, 3 revoked). Não precisa de stack/banco rodando.
#
# Uso:
#   bash workshop-e2e-stack/scripts/tests/test-auth-keys.sh
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
ENV_FILE="$REPO_ROOT/.env.example"
SQL_FILE="$REPO_ROOT/db/sql/00_auth.sql"

CHECKS=0
ok() {
  CHECKS=$((CHECKS + 1))
  printf '  ok   %s\n' "$1"
}

fail() {
  printf '  FAIL %s\n' "$1" >&2
  exit 1
}

[[ -f "$ENV_FILE" ]] || fail ".env.example não encontrado: $ENV_FILE"
[[ -f "$SQL_FILE" ]] || fail "00_auth.sql não encontrado: $SQL_FILE"

env_key() { # <nome-da-variavel> -> valor sem aspas
  local name="$1" line value
  line="$(grep -E "^${name}=" "$ENV_FILE" | tail -n1 || true)"
  [[ -n "$line" ]] || { echo "chave $name ausente em .env.example" >&2; return 1; }
  value="${line#*=}"
  value="${value%$'\r'}"
  if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
    value="${value:1:${#value}-2}"
  fi
  [[ -n "$value" ]] || { echo "chave $name vazia em .env.example" >&2; return 1; }
  printf '%s' "$value"
}

hash_key() {
  printf '%s' "$1" | sha256sum | cut -d' ' -f1
}

sql_key_hash() { # <id> -> key_value da linha com esse id no INSERT de api_keys
  python3 - "$SQL_FILE" "$1" <<'PY'
import re
import sys

sql = open(sys.argv[1], encoding="utf-8").read()
sql = re.sub(r"--[^\n]*", "", sql)
insert = re.search(
    r"INSERT\s+INTO\s+api_keys\b.*?\bVALUES\s*(.*?)(?:ON\s+CONFLICT|;)",
    sql,
    re.S | re.I,
)
if not insert:
    sys.exit(0)
row = re.search(
    r"\(\s*" + re.escape(sys.argv[2]) + r"\s*,\s*'([0-9a-fA-F]{64})'\s*,",
    insert.group(1),
)
if row:
    print(row.group(1))
PY
}

echo "== hashes das chaves sintéticas (db/sql/00_auth.sql x .env.example) =="
check_key() { # <id> <variavel>
  local id="$1" var="$2" key hash actual
  if ! key="$(env_key "$var")"; then
    fail "não foi possível ler $var de .env.example"
  fi
  hash="$(hash_key "$key")"
  actual="$(sql_key_hash "$id")"
  [[ -n "$actual" ]] || fail "id $id ausente no INSERT INTO api_keys de 00_auth.sql"
  if [[ "$actual" != "$hash" ]]; then
    fail "id $id ($var): hash em 00_auth.sql não corresponde a .env.example (esperado $hash, encontrado $actual)"
  fi
  ok "id $id ($var) -> $hash"
}

check_key 1 E2E_ADMIN_API_KEY
check_key 2 E2E_SERVICE_BOUND_API_KEY
check_key 3 E2E_REVOKED_API_KEY

echo "OK: $CHECKS verificações do test-auth-keys passaram."
