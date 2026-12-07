#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

stop_process_group "$RUNS_DIR/proxy.pid" "proxy"
wait_port_free "$E2E_PROXY_PORT" "proxy"
# Remove só a rota do proxy desta stack (WORKS-60); o daemon do portless é compartilhado
# e nunca é derrubado aqui.
e2e_route_unregister "$E2E_WORKER" proxy
