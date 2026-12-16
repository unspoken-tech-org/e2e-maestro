#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

docker compose --progress=plain -p workshop-e2e-stack -f "$E2E_ROOT/db/compose.e2e.yml" down --volumes --remove-orphans
echo "[db] Postgres E2E removido."
