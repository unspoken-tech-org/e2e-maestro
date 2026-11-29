#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(dirname "$0")"
"$SCRIPT_DIR/db-down.sh"
"$SCRIPT_DIR/db-up.sh"
