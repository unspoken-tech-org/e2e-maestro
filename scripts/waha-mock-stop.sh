#!/usr/bin/env bash
# Encerra o Fake WAHA local (scripts/waha-mock-start.sh) e libera a porta.
#
# Uso:
#   bash workshop-e2e-stack/scripts/waha-mock-stop.sh
#
# É seguro rodar sem o mock ativo: apenas informa que não há PID/porta ocupada.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

ENV_FILE="$RUNS_DIR/waha.env"
PORT="$E2E_WAHA_PORT"
if [[ -f "$ENV_FILE" ]]; then
  saved_port="$(sed -n 's/^WAHA_PORT=//p' "$ENV_FILE" | head -n1)"
  [[ -n "$saved_port" ]] && PORT="$saved_port"
fi

stop_process_group "$RUNS_DIR/waha.pid" "waha"
wait_port_free "$PORT" "waha"
# Remove só a rota do Fake WAHA desta stack (WORKS-60).
e2e_route_unregister "$E2E_WORKER" waha
rm -f "$ENV_FILE"
