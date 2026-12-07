#!/usr/bin/env bash
# Inspeciona e encerra processos/containers vivos da stack E2E. A detecção usa
# os PID files de .runs (w1) e .runs/w<k> (workers), as portas canônicas da
# stack e assinatura de comando/cwd para capturar órfãos sem PID file.
#
# Uso:
#   bash e2e-maestro/scripts/stack-procs.sh list          # tabela (default)
#   bash e2e-maestro/scripts/stack-procs.sh kill --all    # encerra tudo
#   bash e2e-maestro/scripts/stack-procs.sh kill api web  # componentes
#   bash e2e-maestro/scripts/stack-procs.sh kill w2 w3    # workers inteiros
#   bash e2e-maestro/scripts/stack-procs.sh kill w2:api   # combinação
#   bash e2e-maestro/scripts/stack-procs.sh kill 12345    # PID numérico
#
# Alvos do kill:
#   <pid>          encerra apenas aquele processo (não o grupo)
#   api|proxy|web  componente em todos os workers
#   waha           Fake WAHA local (scripts/waha-mock.py) e/ou container WAHA real
#   db             container Postgres E2E (docker stop -t 10)
#   w1..w6         todos os componentes do worker
#   w<k>:<comp>    combinação worker + componente
#
# SIGTERM é enviado primeiro; após 10s o que restar recebe SIGKILL.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/stack-unit.sh
source "$(dirname "$0")/stack-unit.sh"

SCRIPTS="$E2E_ROOT/scripts"
WORKERS_UP="$SCRIPTS/workers-up.sh"
RUNS_ROOT="$E2E_ROOT/.runs"
STACK_STATE="$RUNS_ROOT/stack.env"
MAX_WORKERS=6

usage() {
  sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

API_BASE_DIR="$API_DIR"
FRONT_BASE_DIR="$FRONT_DIR"
API_WORKTREE="$RUNS_ROOT/worktrees/api"
FRONT_WORKTREE="$RUNS_ROOT/worktrees/front"

if [[ -f "$STACK_STATE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$STACK_STATE"
  set +a
fi
if [[ -f "$STACK_UNIT_MARKER" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$STACK_UNIT_MARKER"
  set +a
fi
STACK_SYSTEMD_UNIT="${STACK_SYSTEMD_UNIT:-}"
API_BASE_DIR="${API_BASE_DIR:-$API_DIR}"
FRONT_BASE_DIR="${FRONT_BASE_DIR:-$FRONT_DIR}"
API_WORKTREE="${API_WORKTREE:-$RUNS_ROOT/worktrees/api}"
FRONT_WORKTREE="${FRONT_WORKTREE:-$RUNS_ROOT/worktrees/front}"
WAHA_CONTAINER="${WAHA_CONTAINER:-$E2E_WAHA_CONTAINER}"

norm() {
  realpath -m "$1" 2>/dev/null || printf '%s\n' "$1"
}

RUNS_ROOT_NORM="$(norm "$RUNS_ROOT")"
API_DIR_NORM="$(norm "$API_DIR")"
API_BASE_NORM="$(norm "$API_BASE_DIR")"
FRONT_DIR_NORM="$(norm "$FRONT_DIR")"
FRONT_BASE_NORM="$(norm "$FRONT_BASE_DIR")"

# Portas canônicas por worker (a tabela vive em workers-up.sh --env).
declare -A W_RUNS=() W_API=() W_PROXY=() W_WEB=()
declare -A PORT_COMP=() PORT_WORKER=()
for ((k = 1; k <= MAX_WORKERS; k++)); do
  env_out="$(bash "$WORKERS_UP" --env "$k")"
  W_RUNS[$k]="$(sed -n 's/^export E2E_RUNS_DIR=//p' <<<"$env_out")"
  W_API[$k]="$(sed -n 's/^export E2E_API_PORT=//p' <<<"$env_out")"
  W_PROXY[$k]="$(sed -n 's/^export E2E_PROXY_PORT=//p' <<<"$env_out")"
  W_WEB[$k]="$(sed -n 's/^export E2E_WEB_PORT=//p' <<<"$env_out")"
  PORT_COMP[${W_API[$k]}]="api"
  PORT_WORKER[${W_API[$k]}]="$k"
  PORT_COMP[${W_PROXY[$k]}]="proxy"
  PORT_WORKER[${W_PROXY[$k]}]="$k"
  PORT_COMP[${W_WEB[$k]}]="web"
  PORT_WORKER[${W_WEB[$k]}]="$k"
done
PORT_COMP[$E2E_DB_PORT]="db"
PORT_WORKER[$E2E_DB_PORT]="-"
# Fake WAHA é um serviço único da stack (como o Postgres), compartilhado pelos workers.
PORT_COMP[$E2E_WAHA_PORT]="waha"
PORT_WORKER[$E2E_WAHA_PORT]="-"

declare -A E_COMP=() E_WORKER=() E_PORT=() E_STATUS=() E_ORIGIN=() E_PIDS=() E_LEADER=()
STALE_ROWS=()
DB_CONTAINER=""
WAHA_CTR=""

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
  tr '\0' '\n' <"/proc/$1/environ" 2>/dev/null | grep -m1 "^$2=" | cut -d= -f2- || true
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

web_port_from_cmd() {
  local port
  port="$(sed -n 's/.*--web-port=\([0-9][0-9]*\).*/\1/p' <<<"$1" | tail -n1 || true)"
  if [[ -n "$port" ]]; then printf '%s\n' "$port"; fi
}

worker_from_runs_dir() {
  local dir="${1%/}" k
  [[ -n "$dir" ]] || return 1
  dir="$(norm "$dir")"
  if [[ "$dir" == "$RUNS_ROOT_NORM" ]]; then
    printf '1\n'
    return 0
  fi
  if [[ "$dir" == "$RUNS_ROOT_NORM"/w* ]]; then
    k="${dir##*/w}"
    if [[ "$k" =~ ^[1-9][0-9]*$ ]] && (( k <= MAX_WORKERS )); then
      printf '%s\n' "$k"
      return 0
    fi
  fi
  return 1
}

origin_rank() {
  case "$1" in
    pidfile) printf '3\n' ;;
    porta) printf '2\n' ;;
    cmd) printf '1\n' ;;
    *) printf '0\n' ;;
  esac
}

register() {
  local pid="$1" comp="$2" worker="$3" port="$4" origin="$5"
  local key pgid cur_rank new_rank
  pid_alive "$pid" || return 0
  pgid="$(pid_pgid "$pid")"
  [[ -n "$pgid" ]] || pgid="$pid"
  key="$pgid"

  if [[ -z "${E_PIDS[$key]:-}" ]]; then
    E_PIDS[$key]="$pid"
  elif [[ " ${E_PIDS[$key]} " != *" $pid "* ]]; then
    E_PIDS[$key]+=" $pid"
  fi
  if [[ -z "${E_COMP[$key]:-}" || "${E_COMP[$key]}" == "?" ]]; then
    if [[ "$comp" != "?" ]]; then E_COMP[$key]="$comp"; fi
  fi
  if [[ -z "${E_WORKER[$key]:-}" || "${E_WORKER[$key]}" == "?" ]]; then
    if [[ "$worker" != "?" && "$worker" != "-" ]]; then E_WORKER[$key]="$worker"; fi
  fi
  if [[ -z "${E_WORKER[$key]:-}" ]]; then E_WORKER[$key]="$worker"; fi
  if [[ -z "${E_PORT[$key]:-}" && -n "$port" ]]; then E_PORT[$key]="$port"; fi
  if [[ "$pid" == "$pgid" ]]; then E_LEADER[$key]="$pid"; fi
  if [[ -z "${E_LEADER[$key]:-}" ]]; then E_LEADER[$key]="$pid"; fi

  cur_rank="$(origin_rank "${E_ORIGIN[$key]:-}")"
  new_rank="$(origin_rank "$origin")"
  if (( new_rank > cur_rank )); then
    E_ORIGIN[$key]="$origin"
    case "$origin" in
      pidfile) E_STATUS[$key]="vivo (pidfile)" ;;
      porta) E_STATUS[$key]="vivo (órfão via porta)" ;;
      cmd) E_STATUS[$key]="vivo (órfão via cmd)" ;;
    esac
  fi
}

classify_pid() {
  local pid="$1" cmd cwd comp="" port="" worker="" under_temp=0
  cmd="$(pid_cmdline "$pid")"
  cwd="$(pid_cwd "$pid")"
  [[ -n "$cmd" && -n "$cwd" ]] || return 1
  cwd="$(norm "$cwd")"

  if path_under "$cwd" "$RUNS_ROOT_NORM/worktrees"; then under_temp=1; fi

  if [[ "$cmd" == *"$E2E_ROOT/scripts/proxy.py"* ]]; then
    comp="proxy"
  elif [[ "$cmd" == *"$E2E_ROOT/scripts/waha-mock.py"* ]]; then
    comp="waha"
  elif [[ "$cmd" == *gradle* || "$cmd" == *Gradle* || "$cmd" == *bootRun* || "$cmd" == *java* ]]; then
    if (( under_temp == 1 )) || path_under "$cwd" "$API_DIR_NORM" || path_under "$cwd" "$API_BASE_NORM"; then
      comp="api"
    fi
  elif [[ "$cmd" == *flutter* || "$cmd" == *dart* ]]; then
    if (( under_temp == 1 )) || path_under "$cwd" "$FRONT_DIR_NORM" || path_under "$cwd" "$FRONT_BASE_NORM"; then
      comp="web"
    fi
  fi
  [[ -n "$comp" ]] || return 1

  case "$comp" in
    proxy) port="$(env_var_of_pid "$pid" E2E_PROXY_PORT)" ;;
    api) port="$(env_var_of_pid "$pid" SERVER_PORT)" ;;
    web) port="$(web_port_from_cmd "$cmd")" ;;
    waha) port="$(env_var_of_pid "$pid" E2E_WAHA_PORT)" ;;
  esac

  # Processos no checkout principal (API_DIR/FRONT_DIR) só entram se estiverem
  # numa porta E2E: evita matar o dev local (API :8080 / flutter run avulso).
  # proxy/waha rodam a partir de e2e-maestro/scripts e têm assinatura própria.
  if (( under_temp == 0 )) && [[ "$comp" != "proxy" && "$comp" != "waha" ]]; then
    if [[ -z "$port" || -z "${PORT_WORKER[$port]:-}" ]]; then
      return 1
    fi
  fi

  if [[ -n "$port" && -n "${PORT_WORKER[$port]:-}" ]]; then
    worker="${PORT_WORKER[$port]}"
  else
    worker="$(worker_from_runs_dir "$(env_var_of_pid "$pid" E2E_RUNS_DIR)" || true)"
    if [[ -z "$worker" ]]; then worker="?"; fi
  fi
  printf '%s|%s|%s\n' "$comp" "$worker" "$port"
}

detect_db() {
  local line
  DB_CONTAINER=""
  command -v docker >/dev/null 2>&1 || return 0
  line="$(docker ps --filter 'name=^e2e-maestro-db$' --format '{{.ID}}|{{.Status}}' 2>/dev/null | head -n1 || true)"
  [[ -n "$line" ]] || return 0
  DB_CONTAINER="${line%%|*}"
}

# O WAHA real é um container único da stack (como o Postgres), não um processo
# com PID file. Só conta se estiver rodando; um container parado não ocupa porta.
detect_waha_container() {
  local line
  WAHA_CTR=""
  command -v docker >/dev/null 2>&1 || return 0
  line="$(docker ps --filter "name=^${WAHA_CONTAINER}$" --format '{{.ID}}|{{.Status}}' 2>/dev/null | head -n1 || true)"
  [[ -n "$line" ]] || return 0
  WAHA_CTR="${line%%|*}"
}

pidfile_port() {
  local k="$1" comp="$2" port=""
  case "$comp" in
    api) printf '%s\n' "${W_API[$k]}" ;;
    proxy) printf '%s\n' "${W_PROXY[$k]}" ;;
    web) printf '%s\n' "${W_WEB[$k]}" ;;
    waha)
      # O mock pode ter sido iniciado com --port; waha.env guarda a porta real.
      if [[ -f "${W_RUNS[$k]}/waha.env" ]]; then
        port="$(sed -n 's/^WAHA_PORT=//p' "${W_RUNS[$k]}/waha.env" 2>/dev/null | head -n1)"
      fi
      printf '%s\n' "${port:-$E2E_WAHA_PORT}"
      ;;
  esac
}

collect_processes() {
  local k comp pidfile pid port d out c w p
  STALE_ROWS=()
  for ((k = 1; k <= MAX_WORKERS; k++)); do
    for comp in api proxy web waha; do
      pidfile="${W_RUNS[$k]}/$comp.pid"
      [[ -f "$pidfile" ]] || continue
      pid="$(tr -dc '0-9' <"$pidfile" 2>/dev/null || true)"
      port="$(pidfile_port "$k" "$comp")"
      if pid_alive "$pid"; then
        register "$pid" "$comp" "$k" "$port" pidfile
      else
        STALE_ROWS+=("$comp|$k|${pid:-?}|$port")
      fi
    done
  done

  for port in "${!PORT_COMP[@]}"; do
    [[ "${PORT_COMP[$port]}" == "db" ]] && continue
    pid="$(listener_pid "$port")"
    [[ -n "$pid" ]] || continue
    # A porta do WAHA é reservada da stack, mas só pertence a ela se for o mock.
    if [[ "${PORT_COMP[$port]}" == "waha" && "$(pid_cmdline "$pid")" != *"scripts/waha-mock.py"* ]]; then
      continue
    fi
    register "$pid" "${PORT_COMP[$port]}" "${PORT_WORKER[$port]}" "$port" porta
  done

  for d in /proc/[0-9]*; do
    pid="${d##*/}"
    [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
    pid_alive "$pid" || continue
    if out="$(classify_pid "$pid")"; then
      IFS='|' read -r c w p <<<"$out"
      register "$pid" "$c" "$w" "$p" cmd
    fi
  done

  detect_db
  detect_waha_container
}

worker_label() {
  case "$1" in
    1|2|3) printf 'w%s\n' "$1" ;;
    -) printf '%s\n' "-" ;;
    *) printf '%s\n' "?" ;;
  esac
}

sort_key() {
  local worker="$1" comp="$2" stale="$3" wr cr
  case "$worker" in
    1|2|3) wr="$worker" ;;
    -) wr=9 ;;
    *) wr=8 ;;
  esac
  case "$comp" in
    api) cr=1 ;;
    proxy) cr=2 ;;
    web) cr=3 ;;
    waha) cr=4 ;;
    db) cr=5 ;;
    *) cr=6 ;;
  esac
  printf '%02d%02d%02d' "$wr" "$cr" "$stale"
}

print_table() {
  local key comp worker port status pid row
  local -a rows=()
  for key in "${!E_COMP[@]}"; do
    comp="${E_COMP[$key]:-?}"
    worker="${E_WORKER[$key]:-?}"
    port="${E_PORT[$key]:-}"
    status="${E_STATUS[$key]:-vivo}"
    pid="${E_LEADER[$key]:-$key}"
    rows+=("$(sort_key "$worker" "$comp" 0)|$comp|$worker|$pid|$port|$status")
  done
  for row in "${STALE_ROWS[@]}"; do
    IFS='|' read -r comp worker pid port <<<"$row"
    rows+=("$(sort_key "$worker" "$comp" 1)|$comp|$worker|$pid|$port|pidfile obsoleto")
  done
  if [[ -n "$DB_CONTAINER" ]]; then
    rows+=("$(sort_key - db 0)|db|-|${DB_CONTAINER:0:12}|$E2E_DB_PORT|vivo (container)")
  fi
  if [[ -n "$WAHA_CTR" ]]; then
    rows+=("$(sort_key - waha 0)|waha|-|${WAHA_CTR:0:12}|${WAHA_PORT:-$E2E_WAHA_PORT}|vivo (container)")
  fi

  if (( ${#rows[@]} == 0 )); then
    echo "[procs] nenhum processo/container da stack encontrado."
    return 0
  fi

  printf '%-10s %-7s %-14s %-6s %s\n' "COMPONENTE" "WORKER" "PID/CTR" "PORTA" "STATUS"
  while IFS= read -r row; do
    IFS='|' read -r _ comp worker pid port status <<<"$row"
    printf '%-10s %-7s %-14s %-6s %s\n' \
      "$comp" "$(worker_label "$worker")" "$pid" "${port:--}" "$status"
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
    [[ "$1" == "api" || "$1" == "proxy" || "$1" == "web" || "$1" == "waha" || "$1" == "db" ]] ||
    [[ "$1" =~ ^w[1-6]$ ]] ||
    [[ "$1" =~ ^w[1-6]:(api|proxy|web|waha|db)$ ]]
}

declare -A SELECTED_PGIDS=()
SELECTED_STALE=()
EXPLICIT_PIDS=()
SELECT_DB=0
SELECT_WAHA=0
ALL=0

select_by_fields() {
  local comp_pat="$1" worker_pat="$2" key comp worker row
  for key in "${!E_COMP[@]}"; do
    comp="${E_COMP[$key]:-?}"
    worker="${E_WORKER[$key]:-?}"
    if [[ "$comp_pat" != "*" && "$comp" != "$comp_pat" ]]; then continue; fi
    if [[ "$worker_pat" != "*" && "$worker" != "$worker_pat" ]]; then continue; fi
    SELECTED_PGIDS[$key]=1
  done
  for row in "${STALE_ROWS[@]}"; do
    IFS='|' read -r comp worker _ _ <<<"$row"
    if [[ "$comp_pat" != "*" && "$comp" != "$comp_pat" ]]; then continue; fi
    if [[ "$worker_pat" != "*" && "$worker" != "$worker_pat" ]]; then continue; fi
    SELECTED_STALE+=("$row")
  done
}

select_target() {
  local target="$1" worker comp
  if [[ "$target" =~ ^[0-9]+$ ]]; then
    EXPLICIT_PIDS+=("$target")
    return 0
  fi
  if [[ "$target" == "db" ]]; then
    SELECT_DB=1
    return 0
  fi
  if [[ "$target" == "waha" ]]; then
    SELECT_WAHA=1
    select_by_fields "waha" "*"
    return 0
  fi
  if [[ "$target" =~ ^w[1-6]$ ]]; then
    select_by_fields "*" "${target#w}"
    return 0
  fi
  if [[ "$target" =~ ^w([1-6]):(api|proxy|web|waha|db)$ ]]; then
    worker="${BASH_REMATCH[1]}"
    comp="${BASH_REMATCH[2]}"
    if [[ "$comp" == "db" ]]; then
      SELECT_DB=1
    else
      select_by_fields "$comp" "$worker"
    fi
    return 0
  fi
  select_by_fields "$target" "*"
}

cleanup_selected_pidfiles() {
  local key comp worker row
  for key in "${!SELECTED_PGIDS[@]}"; do
    comp="${E_COMP[$key]:-}"
    worker="${E_WORKER[$key]:-}"
    if [[ "$comp" =~ ^(api|proxy|web|waha)$ && "$worker" =~ ^[1-6]$ ]]; then
      clean_pidfile "${W_RUNS[$worker]}/$comp.pid"
    fi
  done
  for row in "${SELECTED_STALE[@]}"; do
    IFS='|' read -r comp worker _ _ <<<"$row"
    if [[ "$worker" =~ ^[1-6]$ ]]; then
      clean_pidfile "${W_RUNS[$worker]}/$comp.pid"
    fi
  done
}

kill_selected() {
  local rc=0 key pgid pid comp worker remaining deadline
  local -A group_kill=() explicit_only=() disp_comp=() disp_worker=() disp_pid=()

  for key in "${!SELECTED_PGIDS[@]}"; do
    group_kill[$key]=1
    disp_comp[$key]="${E_COMP[$key]:-?}"
    disp_worker[$key]="${E_WORKER[$key]:-?}"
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
    disp_worker[$pid]="?"
    disp_pid[$pid]="$pid"
  done

  if (( ${#group_kill[@]} == 0 && ${#explicit_only[@]} == 0 )); then
    echo "[procs] nenhum processo vivo para os alvos informados."
  fi

  for pgid in "${!group_kill[@]}"; do
    echo "[procs] encerrando ${disp_comp[$pgid]} $(worker_label "${disp_worker[$pgid]}") (pgid=$pgid, pid=${disp_pid[$pgid]})..."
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
      rm -f "$RUNS_ROOT/waha-real.env"
    else
      echo "[procs] nenhum container WAHA real em execucao."
    fi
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
  if [[ -n "$STACK_SYSTEMD_UNIT" ]]; then
    echo "[procs] unidade systemd: $STACK_SYSTEMD_UNIT ($(stack_unit_state "$STACK_SYSTEMD_UNIT"))"
  else
    echo "[procs] unidade systemd: nenhuma (caminho setsid/fallback)"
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
      echo "[procs] alvo inválido: '$target' (use PID, api|proxy|web|waha|db, w1..w3 ou w<k>:<comp>)." >&2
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
  for key in "${!SELECTED_PGIDS[@]}"; do
    echo "[procs] alvo: ${E_COMP[$key]:-?} $(worker_label "${E_WORKER[$key]:-?}")"
  done
else
  for target in "$@"; do select_target "$target"; done
fi

kill_selected
exit $?
