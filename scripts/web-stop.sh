#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

stop_process_group "$RUNS_DIR/web.pid" "web"
wait_port_free "$E2E_WEB_PORT" "web"
# Config de runtime injetado no index.html (WORKS-68): tem a devApiKey do worker e só
# vale para o processo que acabou de sair.
rm -f "$RUNS_DIR/web.runtime-config.json"
# Remove só a rota do web desta stack (WORKS-60): nunca o proxy compartilhado.
e2e_route_unregister "$E2E_WORKER" web

if [[ -f "$RUNS_DIR/web.worktree" ]]; then
  BASE_REPO="$(sed -n '1p' "$RUNS_DIR/web.worktree")"
  WT_DIR="$(sed -n '2p' "$RUNS_DIR/web.worktree")"
  if [[ -n "$WT_DIR" && -d "$WT_DIR" ]]; then
    git -C "$BASE_REPO" worktree remove --force "$WT_DIR" 2>/dev/null || rm -rf "$WT_DIR"
    echo "[web] worktree temporário removido ($WT_DIR)."
  fi
  rm -f "$RUNS_DIR/web.worktree"
fi
