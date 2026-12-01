#!/usr/bin/env bash
# Sobe (de forma idempotente) as stacks extras dos workers 2..N para rodar a suíte
# em paralelo (`run-suite.sh --jobs N`). O Worker 1 é a stack padrão (já no ar);
# este script só CHECA a saúde dele — nunca sobe nem derruba o Worker 1.
#
# Uso:
#   bash e2e-maestro/scripts/workers-up.sh <N>          # N = 1..3 (1 = só checa o Worker 1)
#   bash e2e-maestro/scripts/workers-up.sh --check <k>  # sai 0 se o worker k está saudável
#   bash e2e-maestro/scripts/workers-up.sh --env <k>    # imprime os `export` do worker k
#
# Isolamento por worker k (k=1 é a stack padrão, compatível com o quickstart):
#   E2E_RUNS_DIR          .runs            | .runs/w<k>
#   E2E_DB_NAME           workshop_db      | workshop_db_w<k>   (mesmo Postgres :5545)
#   E2E_API_PORT          8085             | 8085 + (k-1)*10    (w2=8095, w3=8105)
#   E2E_PROXY_PORT        8086             | 8086 + (k-1)*10    (w2=8096, w3=8106)
#   E2E_WEB_PORT          3000             | 3000 + (k-1)*2     (w2=3002, w3=3004)
#   E2E_STORAGE_NAMESPACE e2e_maestro      | e2e_maestro_w<k>
#
# Cada worker tem a PRÓPRIA database: api_keys/token_version ficam isolados, então a
# mesma E2E_ADMIN_API_KEY pode ser usada em paralelo (uma sessão por database).
# Ordem por worker: db-create-worker -> api-start (Flyway cria o schema na database
# nova) -> proxy-start -> web-start. Os workers sobem em SÉRIE: o `flutter run` pega o
# startup lock do SDK e roda `pub get` no mesmo diretório do front; em série não há
# disputa, e depois do boot cada instância compila em `.dart_tool/flutter_build/<hash>`
# próprio (o hash muda com os --dart-define, que diferem por worker).
set -euo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$E2E_ROOT/scripts"
MAX_WORKERS=3

usage() {
  sed -n 2,10p "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

validate_k() {
  local k="$1" min="${2:-1}"
  if [[ ! "$k" =~ ^[0-9]+$ ]] || (( k < min || k > MAX_WORKERS )); then
    echo "[workers] ERRO: worker inválido '$k' (use $min..$MAX_WORKERS)." >&2
    exit 2
  fi
}

# Imprime as variáveis do worker k como `export VAR=valor` (usado também por
# workers-down.sh e run-suite.sh, para a tabela de portas morar em um lugar só).
worker_env() {
  local k="$1"
  if (( k == 1 )); then
    cat <<EOF
export E2E_RUNS_DIR=$E2E_ROOT/.runs
export E2E_DB_NAME=workshop_db
export E2E_API_PORT=8085
export E2E_PROXY_PORT=8086
export E2E_WEB_PORT=3000
export E2E_STORAGE_NAMESPACE=e2e_maestro
EOF
  else
    cat <<EOF
export E2E_RUNS_DIR=$E2E_ROOT/.runs/w$k
export E2E_DB_NAME=workshop_db_w$k
export E2E_API_PORT=$((8085 + (k - 1) * 10))
export E2E_PROXY_PORT=$((8086 + (k - 1) * 10))
export E2E_WEB_PORT=$((3000 + (k - 1) * 2))
export E2E_STORAGE_NAMESPACE=e2e_maestro_w$k
EOF
  fi
}

port_open() {
  python3 -c "import socket, sys; s=socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1])))==0 else 1)" "$1"
}
api_healthy()   { curl -fsS --max-time 3 "http://127.0.0.1:$1/actuator/health" >/dev/null 2>&1; }
proxy_healthy() { port_open "$1"; }
web_healthy()   { curl -fsS --max-time 3 "http://localhost:$1" >/dev/null 2>&1; }

# Saúde do worker k numa subshell (não vaza as variáveis dele para o chamador).
worker_healthy() {
  local k="$1"
  (
    eval "$(worker_env "$k")"
    api_healthy "$E2E_API_PORT" && proxy_healthy "$E2E_PROXY_PORT" && web_healthy "$E2E_WEB_PORT"
  )
}

report_w1() (
  eval "$(worker_env 1)"
  local ok=0
  api_healthy "$E2E_API_PORT"     || { echo "[workers] w1: API :$E2E_API_PORT fora do ar." >&2; ok=1; }
  proxy_healthy "$E2E_PROXY_PORT" || { echo "[workers] w1: proxy :$E2E_PROXY_PORT fora do ar." >&2; ok=1; }
  web_healthy "$E2E_WEB_PORT"     || { echo "[workers] w1: Flutter Web :$E2E_WEB_PORT fora do ar." >&2; ok=1; }
  if (( ok != 0 )); then
    echo "[workers] Suba o Worker 1 antes (quickstart do AGENTS.md: db-up, api-start, proxy-start, web-start)." >&2
    return 1
  fi
  echo "[workers] w1 saudável (api :$E2E_API_PORT, proxy :$E2E_PROXY_PORT, web :$E2E_WEB_PORT)."
)

# Sobe um componente do worker se ainda não estiver saudável. Porta ocupada por algo
# que não responde como esperado é erro (não mata processo de terceiros).
ensure_component() {
  local label="$1" port="$2" check="$3"; shift 3
  if "$check" "$port"; then
    echo "[workers] w$K: $label já saudável em :$port — reaproveitando."
    return 0
  fi
  if port_open "$port"; then
    echo "[workers] ERRO w$K: porta $port ocupada mas $label não responde. Rode workers-down.sh $K." >&2
    return 1
  fi
  # PID file órfão (processo morto ou de pé sem porta): limpa antes de subir.
  local stop_script="$SCRIPTS/${label}-stop.sh"
  bash "$stop_script" >/dev/null 2>&1 || true
  echo "[workers] w$K: subindo $label em :$port..."
  bash "$@"
}

up_worker() {
  K="$1"
  (
    eval "$(worker_env "$K")"
    mkdir -p "$E2E_RUNS_DIR"
    echo "[workers] === w$K: db=$E2E_DB_NAME api=:$E2E_API_PORT proxy=:$E2E_PROXY_PORT web=:$E2E_WEB_PORT runs=${E2E_RUNS_DIR#"$E2E_ROOT"/} ==="
    bash "$SCRIPTS/db-create-worker.sh" "$E2E_DB_NAME" | grep -v '^\[db-create-worker\] para usar' || true
    ensure_component api   "$E2E_API_PORT"   api_healthy   "$SCRIPTS/api-start.sh"
    ensure_component proxy "$E2E_PROXY_PORT" proxy_healthy "$SCRIPTS/proxy-start.sh"
    ensure_component web   "$E2E_WEB_PORT"   web_healthy   "$SCRIPTS/web-start.sh"
    echo "[workers] w$K pronto."
  )
}

[[ $# -ge 1 ]] || usage
case "$1" in
  -h|--help) usage ;;
  --env)
    [[ $# -eq 2 ]] || usage
    validate_k "$2"; worker_env "$2"; exit 0 ;;
  --check)
    [[ $# -eq 2 ]] || usage
    validate_k "$2"; worker_healthy "$2"; exit $? ;;
esac
[[ $# -eq 1 ]] || usage
N="$1"
validate_k "$N"

# As variáveis do chamador (ex.: um shell com E2E_RUNS_DIR de outro worker) não podem
# vazar para a stack: cada worker recebe a tabela completa via worker_env.
unset E2E_RUNS_DIR E2E_DB_NAME E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_STORAGE_NAMESPACE

report_w1
start=$(date +%s)
for ((k = 2; k <= N; k++)); do
  up_worker "$k"
done
echo "[workers] $N worker(s) prontos em $(( $(date +%s) - start ))s."
