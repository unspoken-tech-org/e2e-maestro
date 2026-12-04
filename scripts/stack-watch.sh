#!/usr/bin/env bash
# Watchdog da stack E2E do Worker 1 criada por stack-up.sh: a cada intervalo
# confere Postgres (container), Fake WAHA (com WAHA_MODE=mock), API, proxy e
# Flutter Web e reinicia só o que caiu, com as mesmas worktrees/flags gravadas
# em .runs/stack.env.
#
# Uso:
#   bash e2e-maestro/scripts/stack-watch.sh start     # processo independente (setsid)
#   bash e2e-maestro/scripts/stack-watch.sh stop
#   bash e2e-maestro/scripts/stack-watch.sh status
#   bash e2e-maestro/scripts/stack-watch.sh run       # loop em primeiro plano
#
# Normalmente iniciado por `stack-up.sh --watch` e parado por `stack-down.sh`
# (antes de tudo, para não ressuscitar processos). Intervalo: E2E_WATCH_INTERVAL_SEC
# (default 15). Estado: .runs/stack-watch.pid e .runs/stack-watch.log.
#
# Regras de reinício:
#   - db ausente (tmpfs): recria (db-up.sh), reinicia a API (Flyway) e roda
#     db-seed.sh --reset;
#   - Fake WAHA morto/sem health: reinicia e reaplica WAHA_START_STATUS;
#   - API: pid morto, ou health falhando 2 ciclos seguidos;
#   - proxy: pid morto ou porta fechada (volta em modo pass, trace zerado);
#   - web: pid morto, ou HTTP falhando 2 ciclos seguidos.
# Workers w2..wN (--jobs) e o WAHA real não são vigiados. O loop termina sozinho
# se .runs/stack.env sumir.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

SCRIPTS="$E2E_ROOT/scripts"
STACK_RUNS_DIR="$E2E_ROOT/.runs"
STACK_STATE="$STACK_RUNS_DIR/stack.env"
WATCH_PID_FILE="$STACK_RUNS_DIR/stack-watch.pid"
WATCH_LOG="$STACK_RUNS_DIR/stack-watch.log"
INTERVAL="${E2E_WATCH_INTERVAL_SEC:-15}"
DB_CONTAINER="e2e-maestro-db"

export E2E_RUNS_DIR="$STACK_RUNS_DIR"
RUNS_DIR="$STACK_RUNS_DIR"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0" >&2
  exit 2
}

watch_alive() {
  [[ -f "$WATCH_PID_FILE" ]] && kill -0 "$(cat "$WATCH_PID_FILE")" 2>/dev/null
}

log() {
  printf '%s [watch] %s\n' "$(date +%H:%M:%S)" "$*"
}

pid_file_alive() {
  local f="$1"
  [[ -f "$f" ]] && kill -0 "$(cat "$f" 2>/dev/null)" 2>/dev/null
}

# Recria o ambiente que stack-up.sh exportou para os scripts de componente.
load_stack_env() {
  set -a
  # shellcheck disable=SC1090
  source "$STACK_STATE"
  set +a
  export API_DIR FRONT_DIR
  export E2E_WAHA_MODE="${WAHA_MODE:-none}"
  export E2E_CORS_EXTRA_ORIGINS="${E2E_CORS_EXTRA_ORIGINS:-}"
  export WHATSAPP_DEV_REDIRECT_TO="${WHATSAPP_DEV_REDIRECT_TO:-}"
  export WHATSAPP_DEV_ALLOWLIST="${WHATSAPP_DEV_ALLOWLIST:-}"
  if [[ "${WAHA_MODE:-none}" != "none" ]]; then
    export WHATSAPP_NOTIFICATIONS_ENABLED=true
    export WHATSAPP_PROVIDER=waha
    export WAHA_BASE_URL="http://127.0.0.1:$E2E_WAHA_PORT"
    export WAHA_SESSION="$E2E_WAHA_SESSION"
    export WAHA_API_KEY="$E2E_WAHA_API_KEY"
  fi
}

db_up() {
  docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$DB_CONTAINER"
}
waha_ok() {
  pid_file_alive "$RUNS_DIR/waha.pid" &&
    curl -fsS --max-time 3 "http://$E2E_WAHA_HOST:$E2E_WAHA_PORT/_mock/health" >/dev/null 2>&1
}
api_ok() {
  curl -fsS --max-time 5 "http://127.0.0.1:$E2E_API_PORT/actuator/health" >/dev/null 2>&1
}
web_ok() {
  curl -fsS --max-time 5 -o /dev/null "http://localhost:$E2E_WEB_PORT/" 2>/dev/null
}

restart_api() {
  log "reiniciando API ($API_DIR)..."
  bash "$SCRIPTS/api-stop.sh" >/dev/null 2>&1 || true
  wait_port_free "$E2E_API_PORT" "api"
  bash "$SCRIPTS/api-start.sh" "$API_DIR" || log "ERRO: API não voltou; tento de novo no próximo ciclo."
}
restart_proxy() {
  log "reiniciando proxy..."
  bash "$SCRIPTS/proxy-stop.sh" >/dev/null 2>&1 || true
  wait_port_free "$E2E_PROXY_PORT" "proxy"
  bash "$SCRIPTS/proxy-start.sh" || log "ERRO: proxy não voltou."
}
restart_web() {
  log "reiniciando Flutter Web ($FRONT_DIR)..."
  bash "$SCRIPTS/web-stop.sh" >/dev/null 2>&1 || true
  wait_port_free "$E2E_WEB_PORT" "web"
  bash "$SCRIPTS/web-start.sh" "$FRONT_DIR" || log "ERRO: Flutter Web não voltou."
}
restart_waha() {
  log "reiniciando Fake WAHA..."
  bash "$SCRIPTS/waha-mock-stop.sh" >/dev/null 2>&1 || true
  wait_port_free "$E2E_WAHA_PORT" "waha"
  if bash "$SCRIPTS/waha-mock-start.sh" && [[ -n "${WAHA_START_STATUS:-}" ]]; then
    waha_mock_apply_status "$WAHA_START_STATUS" || true
  fi
}
recreate_db() {
  log "Postgres ausente: recriando (tmpfs), reiniciando a API e semeando..."
  if ! bash "$SCRIPTS/db-up.sh"; then
    log "ERRO: db-up.sh falhou; tento de novo no próximo ciclo."
    return 0
  fi
  restart_api
  if api_ok; then
    bash "$SCRIPTS/db-seed.sh" --reset || log "ERRO: db-seed.sh falhou."
  fi
}

run_loop() {
  local api_fail=0 web_fail=0
  [[ -f "$STACK_STATE" ]] || { echo "[watch] sem $STACK_STATE; suba a stack antes." >&2; exit 1; }
  load_stack_env
  log "vigiando Worker 1 a cada ${INTERVAL}s (waha=${WAHA_MODE:-none}, pid=$$)."
  trap 'log "encerrado."; exit 0' TERM INT
  while true; do
    sleep "$INTERVAL" &
    wait $! || true
    if [[ ! -f "$STACK_STATE" ]]; then
      log "$STACK_STATE removido; encerrando."
      exit 0
    fi
    if ! db_up; then
      recreate_db
      api_fail=0
      continue
    fi
    if [[ "${WAHA_MODE:-none}" == "mock" ]] && ! waha_ok; then
      restart_waha
    fi
    if ! pid_file_alive "$RUNS_DIR/api.pid"; then
      log "API caiu (pid)."
      restart_api
      api_fail=0
    elif ! api_ok; then
      api_fail=$((api_fail + 1))
      if (( api_fail >= 2 )); then
        log "API sem health por $api_fail ciclos."
        restart_api
        api_fail=0
      fi
    else
      api_fail=0
    fi
    if ! pid_file_alive "$RUNS_DIR/proxy.pid" || ! port_in_use "$E2E_PROXY_PORT"; then
      log "proxy caiu."
      restart_proxy
    fi
    if ! pid_file_alive "$RUNS_DIR/web.pid"; then
      log "Flutter Web caiu (pid)."
      restart_web
      web_fail=0
    elif ! web_ok; then
      web_fail=$((web_fail + 1))
      if (( web_fail >= 2 )); then
        log "Flutter Web sem resposta por $web_fail ciclos."
        restart_web
        web_fail=0
      fi
    else
      web_fail=0
    fi
  done
}

case "${1:-}" in
  start)
    [[ -f "$STACK_STATE" ]] || { echo "[watch] sem $STACK_STATE; suba a stack antes (stack-up.sh)." >&2; exit 1; }
    if watch_alive; then
      echo "[watch] já está rodando (pid=$(cat "$WATCH_PID_FILE"))."
      exit 0
    fi
    : >"$WATCH_LOG"
    setsid bash "$0" run </dev/null >>"$WATCH_LOG" 2>&1 &
    echo "$!" >"$WATCH_PID_FILE"
    echo "[watch] iniciado (pid=$!, intervalo ${INTERVAL}s, log ${WATCH_LOG#"$E2E_ROOT"/})."
    ;;
  stop)
    stop_process_group "$WATCH_PID_FILE" "watch"
    ;;
  status)
    if watch_alive; then
      echo "[watch] rodando (pid=$(cat "$WATCH_PID_FILE"))."
    else
      echo "[watch] parado."
      exit 1
    fi
    ;;
  run) run_loop ;;
  -h|--help|"") usage ;;
  *) usage ;;
esac
