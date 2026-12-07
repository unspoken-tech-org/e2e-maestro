#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

stop_process_group "$RUNS_DIR/api.pid" "api"
wait_port_free "$E2E_API_PORT" "api"
# Só a rota da API desta stack/sessão sai do proxy compartilhado (WORKS-60): web e
# proxy seguem no ar quando o waha-group.sh religa a API no mesmo código.
e2e_route_unregister "$E2E_WORKER" api
rm -f "$RUNS_DIR/api.whatsapp" "$RUNS_DIR/api.source"

if [[ -f "$RUNS_DIR/api.worktree" ]]; then
  BASE_REPO="$(sed -n '1p' "$RUNS_DIR/api.worktree")"
  WT_DIR="$(sed -n '2p' "$RUNS_DIR/api.worktree")"
  if [[ -n "$WT_DIR" && -d "$WT_DIR" ]]; then
    git -C "$BASE_REPO" worktree remove --force "$WT_DIR" 2>/dev/null || rm -rf "$WT_DIR"
    echo "[api] worktree temporário removido ($WT_DIR)."
  fi
  rm -f "$RUNS_DIR/api.worktree"
fi
