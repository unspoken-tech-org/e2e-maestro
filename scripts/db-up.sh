#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

docker compose --progress=plain -p e2e-maestro -f "$E2E_ROOT/db/compose.e2e.yml" up -d --wait
echo "[db] Postgres E2E pronto em $E2E_DB_HOST:$E2E_DB_PORT ($E2E_DB_NAME, tmpfs)."
