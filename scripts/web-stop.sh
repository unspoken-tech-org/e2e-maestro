#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

stop_process_group "$RUNS_DIR/web.pid" "web"
wait_port_free "$E2E_WEB_PORT" "web"
