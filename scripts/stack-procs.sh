#!/usr/bin/env bash
# Inspeciona e encerra processos/containers vivos da stack E2E. A detecção usa
# os PID files de .runs, as portas canônicas da stack e assinatura de comando/cwd
# para capturar órfãos sem PID file.
#
# Uso:
#   bash workshop-e2e-stack/scripts/stack-procs.sh list          # tabela (default)
#   bash workshop-e2e-stack/scripts/stack-procs.sh kill --all    # encerra tudo
#   bash workshop-e2e-stack/scripts/stack-procs.sh kill api proxy
#   bash workshop-e2e-stack/scripts/stack-procs.sh kill waha     # Fake WAHA e/ou WAHA real
#   bash workshop-e2e-stack/scripts/stack-procs.sh kill db
#   bash workshop-e2e-stack/scripts/stack-procs.sh kill 12345    # PID numérico
#
# Alvos do kill:
#   <pid>                encerra apenas aquele processo (não o grupo)
#   api|proxy|waha       componente da stack
#   db                   container Postgres/S3 E2E (docker stop -t 10)
#   --all                tudo acima
#
# SIGTERM é enviado primeiro; após 10s o que restar recebe SIGKILL.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

SCRIPTS="$E2E_ROOT/scripts"
RUNS_ROOT="$E2E_ROOT/.runs"
STACK_STATE="$RUNS_ROOT/stack.env"

usage() {
  sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

WAHA_CONTAINER="${WAHA_CONTAINER:-$E2E_WAHA_CONTAINER}"
WAHA_PORT="${WAHA_PORT:-$E2E_WAHA_PORT}"
if [[ -f "$STACK_STATE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$STACK_STATE"
  set +a
fi
WAHA_CONTAINER="${WAHA_CONTAINER:-$E2E_WAHA_CONTAINER}"
WAHA_PORT="${WAHA_PORT:-$E2E_WAHA_PORT}"

norm() {
  realpath -m "$1" 2>/dev/null || printf '%s\n' "$1"
}

RUNS_ROOT_NORM="$(norm "$RUNS_ROOT")"
API_DIR_NORM="$(norm "${API_DIR:-}")"

declare -A PORT_COMP=(
  ["$E2E_API_PORT"]="api"
  ["$E2E_PROXY_PORT"]="proxy"
  ["$E2E_WAHA_PORT"]="waha"
  ["$E2E_DB_PORT"]="db"
)

pid_alive() {
  local pid="$1" state
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  (( pid > 1 )) || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  state="$(sed 's/^.*) //' "/proc/$pid/stat" 2>/dev/null | cut -d' ' -f1 || true)"
  [[ "$state" != "Z" ]]
}

pid_pgid() {
  local pgid
  pgid="$(ps -o pgid= -p "$1" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -n "$pgid" ]]; then printf '%s\n' "$pgid"; fi
}

pid_cwd() {
  readlink "/proc/$1/cwd" 2>/dev/null || true
}

pid_cmdline() {
  tr '\0' ' ' <"/proc/$1/cmdline" 2>/dev/null || true
}

env_var_of_pid() {
  local envs
  envs="$(tr '\0' '\n' <"/proc/$1/environ" 2>/dev/null || true)"
  awk -v key="$2=" 'index($0, key) == 1 { print substr($0, length(key) + 1); exit }' <<<"$envs"
}

path_under() {
  local path="$1" base="$2"
  [[ -n "$path" && -n "$base" ]] || return 1
  [[ "$path" == "$base" || "$path" == "$base"/* ]]
}

listener_pid() {
  local port="$1" pid=""
  if command -v ss >/dev/null 2>&1; then
    pid="$(ss -ltnpH "sport = :$port" 2>/dev/null | grep -oE 'pid=[0-9]+' | head -n1 | cut -d= -f2 || true)"
  fi
  if [[ -z "$pid" ]] && command -v lsof >/dev/null 2>&1; then
    pid="$(lsof -nP -tiTCP:"$port" -sTCP:LISTEN 2>/dev/null | head -n1 || true)"
  fi
  if [[ -n "$pid" ]]; then printf '%s\n' "$pid"; fi
}

classify_pid() {
  local pid="$1" cmd cwd comp="" port=""
  cmd="$(pid_cmdline "$pid")"
  cwd="$(pid_cwd "$pid")"
  [[ -n "$cmd" && -n "$cwd" ]] || return 1
  cwd="$(norm "$cwd")"

  if [[ "$cmd" == *"$E2E_ROOT/scripts/proxy.py"* ]]; then
    comp="proxy"
  elif [[ "$cmd" == *"$E2E_ROOT/scripts/waha-mock.py"* ]]; then
    comp="waha"
  elif [[ "$cmd" == *gradle* || "$cmd" == *Gradle* || "$cmd" == *bootRun* || "$cmd" == *java* ]]; then
    if path_under "$cwd" "$RUNS_ROOT_NORM/worktrees" || path_under "$cwd" "$API_DIR_NORM"; then
      comp="api"
    fi
  fi
  [[ -n "$comp" ]] || return 1

  case "$comp" in
    proxy) port="$(env_var_of_pid "$pid" E2E_PROXY_PORT)" ;;
    api) port="$(env_var_of_pid "$pid" SERVER_PORT)" ;;
    waha) port="$(env_var_of_pid "$pid" E2E_WAHA_PORT)" ;;
  esac
  [[ -n "$port" ]] || port=""
  # Processos do checkout principal só entram se estiverem na porta E2E:
  # evita matar o dev local (API :8080).
  if [[ "$comp" == "api" ]] && ! path_under "$cwd" "$RUNS_ROOT_NORM/worktrees"; then
    [[ "$port" == "$E2E_API_PORT" ]] || return 1
  fi
  case "$comp" in
    proxy) port="${port:-$E2E_PROXY_PORT}" ;;
    api) port="${port:-$E2E_API_PORT}" ;;
    waha) port="${port:-$E2E_WAHA_PORT}" ;;
  esac
  printf '%s|%s\n' "$comp" "$port"
}

detect_db() {
  local line
  DB_CONTAINER=""
  command -v docker >/dev/null 2>&1 || return 0
  line="$(docker ps --filter 'name=^workshop-e2e-stack-db$' --format '{{.ID}}|{{.Status}}' 2>/dev/null | head -n1 || true)"
  [[ -n "$line" ]] || return 0
  DB_CONTAINER="${line%%|*}"
}

detect_waha_container() {
  local line
  WAHA_CTR=""
  command -v docker >/dev/null 2>&1 || return 0
  line="$(docker ps --filter "name=^${WAHA_CONTAINER}$" --format '{{.ID}}|{{.Status}}' 2>/dev/null | head -n1 || true)"
  [[ -n "$line" ]] || return 0
  WAHA_CTR="${line%%|*}"
}

declare -A E_COMP=() E_PORT=() E_STATUS=() E_ORIGIN=() E_LEADER=()
STALE_ROWS=()
DB_CONTAINER=""
WAHA_CTR=""

origin_rank() {
  case "$1" in
    pidfile) printf '3\n' ;;
    porta) printf '2\n' ;;
    cmd) printf '1\n' ;;
    *) printf '0\n' ;;
  esac
}

register() { # <pid> <comp> <port> <origin>
  local pid="$1" comp="$2" port="$3" origin="$4" pgid key cur_rank new_rank
  pid_alive "$pid" || return 0
  pgid="$(pid_pgid "$pid")"
  [[ -n "$pgid" ]] || pgid="$pid"
  key="$pgid"
  if [[ -z "${E_LEADER[$key]:-}" || "$pid" == "$pgid" ]]; then
    E_LEADER[$key]="$pid"
  fi
  E_COMP[$key]="$comp"
  cur_rank="$(origin_rank "${E_ORIGIN[$key]:-}")"
  new_rank="$(origin_rank "$origin")"
  if (( new_rank > cur_rank )); then
    E_ORIGIN[$key]="$origin"
    E_PORT[$key]="$port"
    case "$origin" in
      pidfile) E_STATUS[$key]="vivo (pidfile)" ;;
      porta) E_STATUS[$key]="vivo (órfão via porta)" ;;
      cmd) E_STATUS[$key]="vivo (órfão via cmd)" ;;
    esac
  fi
}

collect_processes() {
  local comp pidfile pid port d pid_path out c p pdir
  STALE_ROWS=()
  for comp in api proxy waha; do
    pidfile="$RUNS_DIR/$comp.pid"
    [[ -f "$pidfile" ]] || continue
    pid="$(tr -dc '0-9' <"$pidfile" 2>/dev/null || true)"
    case "$comp" in
      api) port="$E2E_API_PORT" ;;
      proxy) port="$E2E_PROXY_PORT" ;;
      waha)
        port="$E2E_WAHA_PORT"
        if [[ -f "$RUNS_DIR/waha.env" ]]; then
          p="$(sed -n 's/^WAHA_PORT=//p' "$RUNS_DIR/waha.env" 2>/dev/null | head -n1)"
          [[ -n "$p" ]] && port="$p"
        fi
        ;;
    esac
    if pid_alive "$pid"; then
      register "$pid" "$comp" "$port" pidfile
    else
      STALE_ROWS+=("$comp|${pid:-?}|$port")
    fi
  done

  for port in "${!PORT_COMP[@]}"; do
    comp="${PORT_COMP[$port]}"
    [[ "$comp" == "db" ]] && continue
    pid="$(listener_pid "$port")"
    [[ -n "$pid" ]] || continue
    if [[ "$comp" == "waha" && "$(pid_cmdline "$pid")" != *"scripts/waha-mock.py"* ]]; then
      continue
    fi
    register "$pid" "$comp" "$port" porta
  done

  for d in /proc/[0-9]*; do
    pid="${d##*/}"
    [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
    pid_alive "$pid" || continue
    if out="$(classify_pid "$pid")"; then
      IFS='|' read -r c p <<<"$out"
      register "$pid" "$c" "$p" cmd
    fi
  done

  detect_db
  detect_waha_container
}

sort_key() {
  local comp="$1" stale="$2" cr
  case "$comp" in
    api) cr=1 ;;
    proxy) cr=2 ;;
    waha) cr=3 ;;
    db) cr=4 ;;
    *) cr=5 ;;
  esac
  printf '%02d%02d' "$cr" "$stale"
}

print_table() {
  local key comp port status pid row
  local -a rows=()
  for key in "${!E_COMP[@]}"; do
    comp="${E_COMP[$key]:-?}"
    port="${E_PORT[$key]:-}"
    status="${E_STATUS[$key]:-vivo}"
    pid="${E_LEADER[$key]:-$key}"
    rows+=("$(sort_key "$comp" 0)|$comp|$pid|$port|$status")
  done
  for row in "${STALE_ROWS[@]}"; do
    IFS='|' read -r comp pid port <<<"$row"
    rows+=("$(sort_key "$comp" 1)|$comp|$pid|$port|pidfile obsoleto")
  done
  if [[ -n "$DB_CONTAINER" ]]; then
    rows+=("$(sort_key db 0)|db|${DB_CONTAINER:0:12}|$E2E_DB_PORT|vivo (container)")
  fi
  if [[ -n "$WAHA_CTR" ]]; then
    rows+=("$(sort_key waha 0)|waha|${WAHA_CTR:0:12}|$WAHA_PORT|vivo (container)")
  fi

  if (( ${#rows[@]} == 0 )); then
    echo "[procs] nenhum processo/container da stack encontrado."
    return 0
  fi

  printf '%-10s %-7s %-14s %-6s %s\n' "COMPONENTE" "WORKER" "PID/CTR" "PORTA" "STATUS"
  while IFS= read -r row; do
    IFS='|' read -r _ comp pid port status <<<"$row"
    printf '%-10s %-7s %-14s %-6s %s\n' "$comp" "w1" "$pid" "${port:--}" "$status"
  done < <(printf '%s\n' "${rows[@]}" | sort -t'|' -k1,1n -s)
}

clean_pidfile() {
  local file="$1" pid
  [[ -f "$file" ]] || return 0
  pid="$(tr -dc '0-9' <"$file" 2>/dev/null || true)"
  if [[ -z "$pid" ]] || ! pid_alive "$pid"; then
    rm -f "$file"
  fi
}

valid_target() {
  [[ "$1" =~ ^[0-9]+$ ]] ||
    [[ "$1" == "api" || "$1" == "proxy" || "$1" == "waha" || "$1" == "db" ]]
}

declare -A SELECTED_PGIDS=()
SELECTED_STALE=()
EXPLICIT_PIDS=()
SELECT_DB=0
SELECT_WAHA=0
ALL=0

select_by_comp() {
  local comp_pat="$1" key row comp
  for key in "${!E_COMP[@]}"; do
    comp="${E_COMP[$key]:-?}"
    if [[ "$comp_pat" != "*" && "$comp" != "$comp_pat" ]]; then continue; fi
    SELECTED_PGIDS[$key]=1
  done
  for row in "${STALE_ROWS[@]}"; do
    IFS='|' read -r comp _ _ <<<"$row"
    if [[ "$comp_pat" != "*" && "$comp" != "$comp_pat" ]]; then continue; fi
    SELECTED_STALE+=("$row")
  done
}

select_target() {
  local target="$1"
  if [[ "$target" =~ ^[0-9]+$ ]]; then
    EXPLICIT_PIDS+=("$target")
    return 0
  fi
  case "$target" in
    db)
      SELECT_DB=1
      ;;
    waha)
      SELECT_WAHA=1
      select_by_comp "waha"
      ;;
    api | proxy)
      select_by_comp "$target"
      ;;
  esac
}

cleanup_selected_pidfiles() {
  local key row comp
  for key in "${!SELECTED_PGIDS[@]}"; do
    comp="${E_COMP[$key]:-}"
    if [[ "$comp" == "api" || "$comp" == "proxy" || "$comp" == "waha" ]]; then
      clean_pidfile "$RUNS_DIR/$comp.pid"
    fi
  done
  for row in "${SELECTED_STALE[@]}"; do
    IFS='|' read -r comp _ _ <<<"$row"
    case "$comp" in
      api | proxy | waha) rm -f "$RUNS_DIR/$comp.pid" ;;
    esac
  done
}

kill_selected() {
  local rc=0 key pgid pid comp remaining deadline
  local -A group_kill=() explicit_only=() disp_comp=() disp_pid=()

  for key in "${!SELECTED_PGIDS[@]}"; do
    group_kill[$key]=1
    disp_comp[$key]="${E_COMP[$key]:-?}"
    disp_pid[$key]="${E_LEADER[$key]:-$key}"
  done

  local my_group
  my_group="$(pid_pgid "$$")"
  for pid in "${EXPLICIT_PIDS[@]}"; do
    if (( pid == 1 || pid == $$ || pid == PPID )); then
      echo "[procs] recusando encerrar pid protegido: $pid" >&2
      rc=1
      continue
    fi
    if ! pid_alive "$pid"; then
      echo "[procs] pid $pid não está vivo — ignorando."
      continue
    fi
    pgid="$(pid_pgid "$pid")"
    if [[ -n "$pgid" && -n "${group_kill[$pgid]:-}" ]]; then
      continue
    fi
    if [[ -n "$my_group" && "$pgid" == "$my_group" ]]; then
      echo "[procs] recusando encerrar pid $pid (mesmo grupo do stack-procs)." >&2
      rc=1
      continue
    fi
    explicit_only[$pid]=1
    disp_comp[$pid]="processo"
    disp_pid[$pid]="$pid"
  done

  if (( ${#group_kill[@]} == 0 && ${#explicit_only[@]} == 0 )); then
    echo "[procs] nenhum processo vivo para os alvos informados."
  fi

  for pgid in "${!group_kill[@]}"; do
    echo "[procs] encerrando ${disp_comp[$pgid]:-?} (pgid=$pgid, pid=${disp_pid[$pgid]:-?})..."
    kill -TERM -- "-$pgid" 2>/dev/null || kill -TERM "$pgid" 2>/dev/null || true
  done
  for pid in "${!explicit_only[@]}"; do
    echo "[procs] encerrando processo pid=$pid..."
    kill -TERM "$pid" 2>/dev/null || true
  done

  deadline=$((SECONDS + 10))
  while (( SECONDS < deadline )); do
    remaining=0
    for pgid in "${!group_kill[@]}"; do
      if kill -0 -- "-$pgid" 2>/dev/null; then
        remaining=1
        break
      fi
    done
    if (( remaining == 0 )); then
      for pid in "${!explicit_only[@]}"; do
        if pid_alive "$pid"; then
          remaining=1
          break
        fi
      done
    fi
    if (( remaining == 0 )); then break; fi
    sleep 0.25
  done

  for pgid in "${!group_kill[@]}"; do
    if kill -0 -- "-$pgid" 2>/dev/null; then
      echo "[procs] SIGKILL no grupo $pgid..." >&2
      kill -KILL -- "-$pgid" 2>/dev/null || true
    fi
  done
  for pid in "${!explicit_only[@]}"; do
    if pid_alive "$pid"; then
      echo "[procs] SIGKILL no pid $pid..." >&2
      kill -KILL "$pid" 2>/dev/null || true
    fi
  done

  for pgid in "${!group_kill[@]}"; do
    if kill -0 -- "-$pgid" 2>/dev/null; then
      echo "[procs] AVISO: grupo $pgid ainda vivo após SIGKILL." >&2
      rc=1
    fi
  done
  for pid in "${!explicit_only[@]}"; do
    if pid_alive "$pid"; then
      echo "[procs] AVISO: pid $pid ainda vivo após SIGKILL." >&2
      rc=1
    fi
  done

  if (( SELECT_WAHA == 1 )); then
    if [[ -n "$WAHA_CTR" ]]; then
      echo "[procs] encerrando container waha real (${WAHA_CTR:0:12})..."
      if ! docker stop -t 30 "$WAHA_CTR" >/dev/null 2>&1; then
        echo "[procs] AVISO: docker stop falhou no container $WAHA_CTR; removendo a forca." >&2
      fi
      if ! docker rm -f "$WAHA_CTR" >/dev/null 2>&1; then
        echo "[procs] AVISO: falha ao remover o container $WAHA_CTR." >&2
        rc=1
      fi
    fi
    rm -f "$RUNS_ROOT/waha-real.env"
  fi

  if (( SELECT_DB == 1 )); then
    if [[ -n "$DB_CONTAINER" ]]; then
      echo "[procs] encerrando container db (${DB_CONTAINER:0:12})..."
      if ! docker stop -t 10 "$DB_CONTAINER" >/dev/null 2>&1; then
        echo "[procs] AVISO: falha ao parar o container $DB_CONTAINER." >&2
        rc=1
      fi
    else
      echo "[procs] nenhum container Postgres da stack em execução."
    fi
  fi

  cleanup_selected_pidfiles
  return "$rc"
}

ACTION="list"
if [[ $# -eq 0 ]]; then
  ACTION="list"
else
  case "$1" in
    list)
      [[ $# -eq 1 ]] || usage
      ACTION="list"
      ;;
    kill)
      shift
      ACTION="kill"
      ;;
    -h|--help) usage ;;
    *)
      echo "[procs] subcomando desconhecido: $1" >&2
      usage
      ;;
  esac
fi

if [[ "$ACTION" == "list" ]]; then
  collect_processes
  if [[ -f "$STACK_STATE" ]]; then
    echo "[procs] stack ativa: ${STACK_STATE#"$E2E_ROOT"/}"
  else
    echo "[procs] sem ${STACK_STATE#"$E2E_ROOT"/} (detecção por PID file/porta/assinatura)"
  fi
  print_table
  exit 0
fi

[[ $# -ge 1 ]] || usage
if [[ "$1" == "--all" ]]; then
  [[ $# -eq 1 ]] || { echo "[procs] --all não combina com outros alvos." >&2; exit 2; }
  ALL=1
else
  for target in "$@"; do
    if ! valid_target "$target"; then
      echo "[procs] alvo inválido: '$target' (use PID, api|proxy|waha|db ou --all)." >&2
      exit 2
    fi
  done
fi

collect_processes
if (( ALL == 1 )); then
  for key in "${!E_COMP[@]}"; do SELECTED_PGIDS[$key]=1; done
  if (( ${#STALE_ROWS[@]} > 0 )); then SELECTED_STALE=("${STALE_ROWS[@]}"); fi
  SELECT_DB=1
  SELECT_WAHA=1
else
  for target in "$@"; do select_target "$target"; done
fi

kill_selected
exit $?
