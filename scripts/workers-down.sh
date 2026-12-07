#!/usr/bin/env bash
# Derruba as stacks extras dos workers (Web -> Proxy -> API), sem deixar processo órfão,
# porta aberta nem rota portless pendente. Por padrão NUNCA toca no Worker 1 nem no
# Postgres nem no proxy compartilhado do portless.
#
# Uso:
#   bash e2e-maestro/scripts/workers-down.sh            # todos os workers k>=2 achados em .runs/w*
#   bash e2e-maestro/scripts/workers-down.sh <N>        # workers 2..N
#   bash e2e-maestro/scripts/workers-down.sh --only <k> # só o worker k (k>=2)
#   bash e2e-maestro/scripts/workers-down.sh --all      # workers k>=2 + Worker 1 + Postgres (db-down.sh)
#
# As databases workshop_db_w<k> não são removidas (somem junto com o container no --all).
# No modo portless, o teardown remove SÓ as rotas desta sessão (w<k>-*.<sessão>);
# `portless proxy stop`/`clean` nunca são usados (o daemon é compartilhado).
set -euo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$E2E_ROOT/scripts"

usage() {
  sed -n 2,17p "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

ALL=0
TARGETS=()
case "${1:-}" in
  -h|--help) usage ;;
  --all)
    [[ $# -eq 1 ]] || usage
    ALL=1 ;;
  --only)
    [[ $# -eq 2 && "$2" =~ ^[0-9]+$ && "$2" -ge 2 ]] || usage
    TARGETS=("$2") ;;
  "") ;;
  *)
    [[ $# -eq 1 && "$1" =~ ^[0-9]+$ && "$1" -ge 1 ]] || usage
    for ((k = 2; k <= $1; k++)); do TARGETS+=("$k"); done
    ;;
esac

if [[ -z "${1:-}" || $ALL -eq 1 ]]; then
  for dir in "$E2E_ROOT"/.runs/w[0-9]*; do
    [[ -d "$dir" ]] || continue
    k="${dir##*/w}"
    [[ "$k" =~ ^[0-9]+$ && "$k" -ge 2 ]] && TARGETS+=("$k")
  done
fi

unset E2E_RUNS_DIR E2E_DB_NAME E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_STORAGE_NAMESPACE E2E_WAHA_PORT E2E_WORKER

down_worker() {
  local k="$1"
  (
    # A tabela de portas/URLs vive em workers-up.sh (--env); k=1 é a stack padrão.
    eval "$(bash "$SCRIPTS/workers-up.sh" --env "$k")"
    # lib.sh: portas efêmeras e rotas desta stack (modo portless).
    # shellcheck source=scripts/lib.sh
    source "$SCRIPTS/lib.sh" >/dev/null
    local sess_label=""
    [[ "$E2E_PORTLESS" == 1 ]] && sess_label=", sessão $E2E_SESSION"
    echo "[workers] === derrubando w$k (web :$E2E_WEB_PORT, proxy :$E2E_PROXY_PORT, api :$E2E_API_PORT$sess_label) ==="
    bash "$SCRIPTS/web-stop.sh"   || true
    bash "$SCRIPTS/proxy-stop.sh" || true
    bash "$SCRIPTS/api-stop.sh"   || true
    # Fake WAHA do grupo ocom (waha-group.sh), se tiver ficado de pé.
    if [[ -f "$E2E_RUNS_DIR/waha.pid" ]]; then bash "$SCRIPTS/waha-mock-stop.sh" || true; fi
    rm -f "$E2E_RUNS_DIR/waha-group.state"
    # Rotas portless que sobraram desta stack (ex.: stop de componente que falhou).
    # Só as desta sessão: outra sessão em paralelo segue intacta.
    e2e_routes_teardown_stack
    local busy=()
    for port in "$E2E_WEB_PORT" "$E2E_PROXY_PORT" "$E2E_API_PORT"; do
      if python3 -c "import socket, sys; s=socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1])))==0 else 1)" "$port"; then
        busy+=("$port")
      fi
    done
    if (( ${#busy[@]} > 0 )); then
      echo "[workers] AVISO w$k: porta(s) ainda abertas: ${busy[*]} (processo fora do PID file? confira com: ss -ltnp)." >&2
      return 1
    fi
    echo "[workers] w$k derrubado."
  )
}

rc=0
if (( ${#TARGETS[@]} == 0 && ALL == 0 )); then
  echo "[workers] nenhum worker k>=2 encontrado em .runs/w* — nada a fazer."
fi
# Ordem decrescente e sem repetição.
mapfile -t TARGETS < <(printf '%s\n' "${TARGETS[@]}" | grep . | sort -rnu || true)
for k in "${TARGETS[@]}"; do
  down_worker "$k" || rc=1
done

if (( ALL == 1 )); then
  down_worker 1 || rc=1
  bash "$SCRIPTS/db-down.sh" || rc=1
fi
exit "$rc"
