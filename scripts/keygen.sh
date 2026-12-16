#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

# Gera e insere uma chave sintética (SHA-256) no banco E2E.
# Uso: keygen.sh [--role ADMIN|SERVICE] [--name "Nome"] [--bound-device "dev-id"] [--inactive] [--key "chave-exata"]
ROLE="ADMIN"
CLIENT_NAME="E2E On-Demand"
USER_ID="e2e-ondemand"
PLATFORM="DESKTOP"
BOUND_DEVICE=""
ACTIVE="true"
PLAIN_KEY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --role) ROLE="$2"; shift 2 ;;
    --name) CLIENT_NAME="$2"; shift 2 ;;
    --user) USER_ID="$2"; shift 2 ;;
    --platform) PLATFORM="$2"; shift 2 ;;
    --bound-device) BOUND_DEVICE="$2"; shift 2 ;;
    --inactive) ACTIVE="false"; shift ;;
    --key) PLAIN_KEY="$2"; shift 2 ;;
    *) echo "Argumento desconhecido: $1" >&2; exit 1 ;;
  esac
done

if [[ -z "$PLAIN_KEY" ]]; then
  PLAIN_KEY="workshop-e2e-stack-$(python3 -c 'import secrets; print(secrets.token_hex(12))')"
fi

KEY_HASH="$(printf '%s' "$PLAIN_KEY" | sha256sum | awk '{print $1}')"

if [[ -n "$BOUND_DEVICE" ]]; then
  BOUND_SQL="'${BOUND_DEVICE//\'/\'\'}'"
  BOUND_AT_SQL="CURRENT_TIMESTAMP"
else
  BOUND_SQL="NULL"
  BOUND_AT_SQL="NULL"
fi

e2e_psql -q <<SQL
INSERT INTO api_keys (
  key_value, client_name, user_identifier, platform, role, description, active, bound_device_id, bound_at
) VALUES (
  '$KEY_HASH',
  '${CLIENT_NAME//\'/\'\'}',
  '${USER_ID//\'/\'\'}',
  '${PLATFORM//\'/\'\'}',
  '${ROLE//\'/\'\'}',
  'Chave sintética gerada por keygen.sh',
  $ACTIVE,
  $BOUND_SQL,
  $BOUND_AT_SQL
)
ON CONFLICT (key_value) DO UPDATE
SET active = EXCLUDED.active,
    role = EXCLUDED.role,
    bound_device_id = EXCLUDED.bound_device_id,
    bound_at = EXCLUDED.bound_at;
SQL

echo "$PLAIN_KEY"
