#!/usr/bin/env bash
# Liga/desliga o WhatsApp automático (Fake WAHA, sessão WORKING) na stack do ambiente
# atual (E2E_RUNS_DIR/E2E_API_PORT/E2E_WAHA_PORT; worker k: eval de workers-up.sh --env k)
# só enquanto roda o grupo `ocom` (run-suite.sh) ou um flow avulso que precise dele.
#
# Uso:
#   bash e2e-maestro/scripts/waha-group.sh up     # Fake WAHA WORKING + API com WAHA
#   bash e2e-maestro/scripts/waha-group.sh down   # desfaz só o que o `up` fez
#   bash e2e-maestro/scripts/waha-group.sh status
#
# up: sobe o Fake WAHA em :$E2E_WAHA_PORT se não estiver saudável, aplica a sessão WORKING
# (POST /_mock/state) e, se a API não subiu apontando para esse WAHA (marcador
# $E2E_RUNS_DIR/api.whatsapp do api-start.sh), religa a API na MESMA ref com
# WHATSAPP_NOTIFICATIONS_ENABLED=true, WHATSAPP_PROVIDER=waha, WAHA_BASE_URL e
# WAHA_SESSION/WAHA_API_KEY (= E2E_WAHA_SESSION/E2E_WAHA_API_KEY do .env), como o
# `stack-up.sh --waha mock --waha-status WORKING`.
# down: religa a API sem WAHA (mesma ref) e para o Fake WAHA, só se foi o `up` que os
# mexeu (estado em $E2E_RUNS_DIR/waha-group.state). Os demais grupos continuam com o
# provider noop (status DISABLED), que é o que os flows deles esperam.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

STATE="$RUNS_DIR/waha-group.state"
MARKER="$RUNS_DIR/api.whatsapp"
WAHA_URL="http://127.0.0.1:$E2E_WAHA_PORT"

waha_up() { curl -fsS --max-time 2 "http://$E2E_WAHA_HOST:$E2E_WAHA_PORT/_mock/health" >/dev/null 2>&1; }
# Ref da API em uso: linha 3 do api.worktree; arquivo antigo (2 linhas) usa o SHA do
# worktree; sem api.worktree, a API roda do checkout de API_DIR (ref vazia).
api_ref() {
  local f="$RUNS_DIR/api.worktree" ref wt
  [[ -f "$f" ]] || return 0
  ref="$(sed -n '3p' "$f")"
  wt="$(sed -n '2p' "$f")"
  if [[ -z "$ref" && -n "$wt" && -d "$wt" ]]; then ref="$(git -C "$wt" rev-parse HEAD)"; fi
  printf '%s\n' "$ref"
}

restart_api() { # <com_waha 0|1> <ref>
  local with="$1" ref="$2" timeout="${E2E_API_TIMEOUT_SEC:-300}"
  bash "$E2E_ROOT/scripts/api-stop.sh" >/dev/null
  if [[ "$with" == 1 ]]; then
    export WHATSAPP_NOTIFICATIONS_ENABLED=true WHATSAPP_PROVIDER=waha
    export WAHA_BASE_URL="$WAHA_URL" WAHA_SESSION="$E2E_WAHA_SESSION" WAHA_API_KEY="$E2E_WAHA_API_KEY"
  else
    unset WHATSAPP_NOTIFICATIONS_ENABLED WHATSAPP_PROVIDER WAHA_BASE_URL WAHA_SESSION WAHA_API_KEY
  fi
  bash "$E2E_ROOT/scripts/api-start.sh" --timeout "$timeout" ${ref:+--ref "$ref"} | grep -E '^\[api\] (pronta|WhatsApp)' || true
  curl -fsS --max-time 5 "http://127.0.0.1:$E2E_API_PORT/actuator/health" >/dev/null
}

cmd="${1:-status}"
case "$cmd" in
  up)
    : >"$STATE"
    if ! waha_up; then
      bash "$E2E_ROOT/scripts/waha-mock-start.sh" | grep -E '^\[waha\] pronto' || true
      waha_up || { echo "[waha-group] ERRO: Fake WAHA não subiu em :$E2E_WAHA_PORT." >&2; exit 1; }
      echo "waha_started" >>"$STATE"
    fi
    waha_mock_apply_status WORKING
    if [[ "$(cat "$MARKER" 2>/dev/null)" != "waha $WAHA_URL" ]]; then
      if [[ ! -f "$RUNS_DIR/api.pid" ]]; then
        echo "[waha-group] ERRO: API :$E2E_API_PORT sem api.pid em $RUNS_DIR (não subiu pelo api-start.sh); não dá para religá-la com WAHA." >&2
        exit 1
      fi
      ref="$(api_ref)"
      echo "[waha-group] religando a API :$E2E_API_PORT com WAHA $WAHA_URL${ref:+ (ref $ref)}..."
      printf 'api_restarted\t%s\n' "$ref" >>"$STATE"
      restart_api 1 "$ref"
    fi
    echo "[waha-group] WhatsApp ligado (Fake WAHA $WAHA_URL, sessão WORKING)."
    ;;
  down)
    if [[ ! -f "$STATE" ]]; then
      echo "[waha-group] nada a desfazer."
      exit 0
    fi
    rc=0
    if grep -q '^api_restarted' "$STATE"; then
      ref="$(awk -F'\t' '$1 == "api_restarted" { print $2; exit }' "$STATE")"
      echo "[waha-group] religando a API :$E2E_API_PORT sem WAHA${ref:+ (ref $ref)}..."
      restart_api 0 "$ref" || rc=1
    fi
    if grep -q '^waha_started' "$STATE"; then
      bash "$E2E_ROOT/scripts/waha-mock-stop.sh" || rc=1
    fi
    rm -f "$STATE"
    exit "$rc"
    ;;
  status)
    echo "api.whatsapp: $(cat "$MARKER" 2>/dev/null || echo '(noop)')"
    if waha_up; then echo "Fake WAHA: no ar em $WAHA_URL"; else echo "Fake WAHA: fora do ar ($WAHA_URL)"; fi
    [[ -f "$STATE" ]] && { echo "estado do up:"; cat "$STATE"; }
    ;;
  *) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
