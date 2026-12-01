#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

MODE="${1:-}"
case "$MODE" in
  pass|502|502:*|403html|403json|403revoked|refresh400)
    echo "$MODE" > "$RUNS_DIR/proxy.mode"
    echo "[proxy] modo alterado para: $MODE"
    ;;
  "")
    if [[ -f "$RUNS_DIR/proxy.mode" ]]; then
      cat "$RUNS_DIR/proxy.mode"
    else
      echo "pass"
    fi
    ;;
  *)
    echo "Uso: proxy-mode.sh [pass|502|502:<METHOD>:<path-sub>|403html|403json|403revoked|refresh400]" >&2
    exit 1
    ;;
esac
