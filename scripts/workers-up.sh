#!/usr/bin/env bash
# Sobe (de forma idempotente) as stacks extras dos workers 2..N para rodar a suíte
# em paralelo (`run-suite.sh --jobs N`). O Worker 1 é a stack padrão (já no ar);
# este script só CHECA a saúde dele — nunca sobe nem derruba o Worker 1.
#
# Uso:
#   bash e2e-maestro/scripts/workers-up.sh <N>          # N = 1..6 (1 = só checa o Worker 1)
#   bash e2e-maestro/scripts/workers-up.sh --check <k>  # sai 0 se o worker k está saudável
#   bash e2e-maestro/scripts/workers-up.sh --env <k>    # imprime os `export` do worker k
#        (modo portless: portas efêmeras de $E2E_RUNS_DIR/ports.env + E2E_WEB_URL da sessão)
#   bash e2e-maestro/scripts/workers-up.sh --ref <ref> <N>          # API dos workers na <ref>
#   bash e2e-maestro/scripts/workers-up.sh --front-ref <ref> <N>    # front dos workers na <ref>
#   bash e2e-maestro/scripts/workers-up.sh --ref <ref> --verify-ref [k]  # exit 0 se a API
#        do worker k (sem k: a stack do ambiente atual) está no ar na <ref>
#   bash e2e-maestro/scripts/workers-up.sh --ref <ref> --verify-ref <k> --only-up  # só os
#        componentes do worker k que estão no ar (pré-checagem do run-suite.sh)
#   bash e2e-maestro/scripts/workers-up.sh --components <k>  # imprime "api proxy web" no ar
#   bash e2e-maestro/scripts/workers-up.sh --check-flyway <N>  # Flyway w2..N == w1
#
# --ref <ref> (fallback: E2E_API_REF; a flag vence): cada worker que ESTE comando subir
# roda `api-start.sh --ref <ref>` (worktree detached da ref em $E2E_RUNS_DIR/worktrees).
# A ref valida antes de subir qualquer coisa (tenta <ref> e origin/<ref> no API_DIR).
# Worker (inclusive o w1, que nunca é subido aqui) já saudável em outra ref ou sem ref
# = erro, sem reaproveitar; na mesma ref (mesmo commit) é reaproveitado. A ref de cada
# stack vem do `$E2E_RUNS_DIR/api.worktree` gravado pelo api-start.sh. --check continua
# checando só a saúde. Sem --ref nem E2E_API_REF: comportamento original.
# --front-ref <ref> (fallback: E2E_FRONT_REF): mesma semântica para o front
# (web-start.sh --ref, $E2E_RUNS_DIR/web.worktree, repo FRONT_DIR).
# Depois de subir, N>=2 compara a versão do Flyway de cada worker com a do w1 e
# aborta se divergir (API de branches diferentes na matriz). Essa checagem roda
# SEMPRE com N>=2, inclusive sem --ref/--front-ref.
#
# Isolamento por worker k (k=1 é a stack padrão, compatível com o quickstart).
# Modo legado (E2E_USE_PORTLESS=0) — portas fixas:
#   E2E_RUNS_DIR          .runs            | .runs/w<k>
#   E2E_DB_NAME           workshop_db      | workshop_db_w<k>   (mesmo Postgres :5545)
#   E2E_API_PORT          8085             | 8085 + (k-1)*10    (w2=8095, w3=8105)
#   E2E_PROXY_PORT        8086             | 8086 + (k-1)*10    (w2=8096, w3=8106)
#   E2E_WEB_PORT          3000             | 3000 + (k-1)*2     (w2=3002, w3=3004)
#   E2E_STORAGE_NAMESPACE e2e_maestro      | e2e_maestro_w<k>
#   E2E_WAHA_PORT         3010             | 3010 + (k-1)*2     (Fake WAHA do grupo ocom)
#
# Modo portless (default quando `portless` está no PATH; WORKS-60): API/proxy/web/Fake
# WAHA de cada worker sobem em porta efêmera livre, gravada em $E2E_RUNS_DIR/ports.env,
# e são publicados em https://w<k>-<serviço>.<sessão>.localhost. A tabela fixa acima
# deixa de valer (só DB/RUNS_DIR/namespace continuam por worker), então duas sessões
# simultâneas — checkouts diferentes — não colidem em porta nem em rota.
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
MAX_WORKERS=6

# lib.sh é a fonte única do modo/sessão/portas (E2E_USE_PORTLESS, E2E_SESSION, rotas).
# shellcheck source=scripts/lib.sh
source "$SCRIPTS/lib.sh"
PORTLESS_MODE="$E2E_PORTLESS"

usage() {
  sed -n 2,50p "$0" | sed 's/^# \{0,1\}//' >&2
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
  if (( PORTLESS_MODE )); then
    worker_env_portless "$k"
    return 0
  fi
  if (( k == 1 )); then
    cat <<EOF
export E2E_RUNS_DIR=$E2E_ROOT/.runs
export E2E_DB_NAME=workshop_db
export E2E_S3_BUCKET=e2e-photos-w1
export E2E_API_PORT=8085
export E2E_PROXY_PORT=8086
export E2E_WEB_PORT=3000
export E2E_STORAGE_NAMESPACE=e2e_maestro
export E2E_WAHA_PORT=3010
EOF
  else
    cat <<EOF
export E2E_RUNS_DIR=$E2E_ROOT/.runs/w$k
export E2E_DB_NAME=workshop_db_w$k
export E2E_S3_BUCKET=e2e-photos-w$k
export E2E_API_PORT=$((8085 + (k - 1) * 10))
export E2E_PROXY_PORT=$((8086 + (k - 1) * 10))
export E2E_WEB_PORT=$((3000 + (k - 1) * 2))
export E2E_STORAGE_NAMESPACE=e2e_maestro_w$k
export E2E_WAHA_PORT=$((3010 + (k - 1) * 2))
EOF
  fi
}

# Env do worker k no modo portless: sem portas fixas. As portas efêmeras da stack
# vêm de $E2E_RUNS_DIR/ports.env (alocadas/persistidas por lib.sh) e as rotas da
# sessão são derivadas de E2E_WORKER, então `--env` continua sendo a fonte da tabela.
worker_env_portless() {
  local k="$1"
  (
    export E2E_WORKER="$k"
    export E2E_RUNS_DIR="$E2E_ROOT/.runs"
    export E2E_STORAGE_NAMESPACE=e2e_maestro
    export E2E_DB_NAME=workshop_db
    # O bucket também é do worker (como o database): herdado do shell pai (w1) ele
    # venceria o default de lib.sh e todos os workers cairiam no mesmo bucket.
    export E2E_S3_BUCKET=e2e-photos-w$k
    if (( k > 1 )); then
      export E2E_RUNS_DIR="$E2E_ROOT/.runs/w$k"
      export E2E_STORAGE_NAMESPACE="e2e_maestro_w$k"
      export E2E_DB_NAME="workshop_db_w$k"
    fi
    # Portas do chamador não valem aqui: quem manda é o ports.env desta stack (se a
    # porta estiver ocupada por outra sessão, e2e_port_reserve realoca no start).
    unset E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
    # shellcheck source=scripts/lib.sh
    source "$SCRIPTS/lib.sh" >/dev/null
    printf 'export E2E_RUNS_DIR=%s\n' "$E2E_RUNS_DIR"
    printf 'export E2E_DB_NAME=%s\n' "$E2E_DB_NAME"
    printf 'export E2E_S3_BUCKET=%s\n' "$E2E_S3_BUCKET"
    printf 'export E2E_WORKER=%s\n' "$E2E_WORKER"
    printf 'export E2E_API_PORT=%s\n' "$E2E_API_PORT"
    printf 'export E2E_PROXY_PORT=%s\n' "$E2E_PROXY_PORT"
    printf 'export E2E_WEB_PORT=%s\n' "$E2E_WEB_PORT"
    printf 'export E2E_WAHA_PORT=%s\n' "$E2E_WAHA_PORT"
    printf 'export E2E_STORAGE_NAMESPACE=%s\n' "$E2E_STORAGE_NAMESPACE"
    printf 'export E2E_WEB_URL=%s\n' "$(e2e_web_url)"
    printf 'export E2E_PROXY_URL=%s\n' "$(e2e_proxy_url)"
  )
}

port_open() {
  python3 -c "import socket, sys; s=socket.socket(); s.settimeout(1); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1])))==0 else 1)" "$1"
}
api_healthy()   { curl -fsS --max-time 3 "$(e2e_api_url)/actuator/health" >/dev/null 2>&1; }
proxy_healthy() { port_open "$E2E_PROXY_PORT"; }
# No modo portless o health do web passa pela rota da sessão (valida proxy + rota + app).
web_healthy()   { curl -fsS --max-time 5 "$(e2e_web_url)" >/dev/null 2>&1; }

# Aplica o ambiente do worker k a esta subshell (worker_env + lib.sh, que resolve as
# portas efêmeras do worker e a sessão portless).
worker_scope() {
  eval "$(worker_env "$1")"
  # shellcheck source=scripts/lib.sh
  source "$SCRIPTS/lib.sh" >/dev/null
}

# Saúde do worker k numa subshell (não vaza as variáveis dele para o chamador).
worker_healthy() {
  local k="$1"
  (
    worker_scope "$k"
    api_healthy && proxy_healthy && web_healthy
  )
}

report_w1() (
  worker_scope 1
  local ok=0
  api_healthy     || { echo "[workers] w1: API $(e2e_api_url) fora do ar." >&2; ok=1; }
  proxy_healthy   || { echo "[workers] w1: proxy :$E2E_PROXY_PORT fora do ar." >&2; ok=1; }
  web_healthy     || { echo "[workers] w1: Flutter Web $(e2e_web_url) fora do ar." >&2; ok=1; }
  if (( ok != 0 )); then
    echo "[workers] Suba o Worker 1 antes (quickstart do AGENTS.md: db-up, api-start, proxy-start, web-start)." >&2
    return 1
  fi
  echo "[workers] w1 saudável (api $(e2e_api_url), proxy :$E2E_PROXY_PORT, web $(e2e_web_url))."
)

# Sobe um componente do worker se ainda não estiver saudável. Porta ocupada por algo
# que não responde como esperado é erro (não mata processo de terceiros).
ensure_component() {
  local label="$1" port_var="$2" check="$3"; shift 3
  local port="${!port_var}"
  if "$check"; then
    echo "[workers] w$K: $label já saudável em :$port — reaproveitando."
    return 0
  fi
  if (( E2E_PORTLESS == 0 )) && port_open "$port"; then
    echo "[workers] ERRO w$K: porta $port ocupada mas $label não responde. Rode workers-down.sh $K." >&2
    return 1
  fi
  # PID file órfão (processo morto ou de pé sem porta): limpa antes de subir.
  local stop_script="$SCRIPTS/${label}-stop.sh"
  bash "$stop_script" >/dev/null 2>&1 || true
  echo "[workers] w$K: subindo $label em :$port..."
  if (( E2E_PORTLESS == 1 )); then
    # Não repassa E2E_*_PORT como pin do chamador: o componente lê ports.env e pode
    # realocar uma porta efêmera sem ser revertido pelo componente seguinte.
    env -u E2E_API_PORT -u E2E_PROXY_PORT -u E2E_WEB_PORT -u E2E_WAHA_PORT bash "$@"
    unset E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT
    worker_scope "$K"
  else
    bash "$@"
  fi
}

# Confere as refs pedidas (API: $API_REF/$API_SHA; front: $FRONT_REF/$FRONT_SHA) do
# worker k (sem k: a stack do ambiente do chamador). <only_up>=1 confere só os
# componentes que estão no ar (pré-checagem de workers k>=2). Subshell: lib.sh lê o
# E2E_RUNS_DIR do worker.
verify_worker_ref() {
  local k="${1:-}" only_up="${2:-0}"
  (
    if [[ -n "$k" ]]; then worker_scope "$k"; else worker_scope_caller; fi
    local label="${k:+w$k}"; label="${label:-stack ${RUNS_DIR#"$E2E_ROOT"/}}"
    local rc=0
    if [[ -n "$API_REF" ]]; then
      if api_healthy; then
        check_component_ref api "$label" "$API_REF" "$API_SHA" || rc=1
      elif [[ "$only_up" != 1 ]]; then
        echo "[ref] ERRO $label: API $(e2e_api_url) fora do ar; não dá para conferir a ref." >&2; rc=1
      fi
    fi
    if [[ -n "$FRONT_REF" ]]; then
      if web_healthy; then
        check_component_ref web "$label" "$FRONT_REF" "$FRONT_SHA" || rc=1
      elif [[ "$only_up" != 1 ]]; then
        echo "[ref] ERRO $label: front $(e2e_web_url) fora do ar; não dá para conferir a ref." >&2; rc=1
      fi
    fi
    exit "$rc"
  )
}

# Stack do ambiente do chamador (sem k): só recarrega lib.sh nele, como já era feito.
worker_scope_caller() {
  # shellcheck source=scripts/lib.sh
  source "$SCRIPTS/lib.sh" >/dev/null
}

# Valida <req> no repo do componente (api|web) e imprime "<ref resolvida> <sha>".
resolve_ref() {
  local comp="$1" req="$2" out ref sha
  out="$(
    # shellcheck disable=SC1091
    source "$SCRIPTS/lib.sh" >/dev/null
    repo="$(component_repo "$comp")"
    if ! r="$(resolve_git_ref "$req" "$repo")"; then
      flag="--ref"; [[ "$comp" == web ]] && flag="--front-ref"
      echo "[workers] ERRO: $flag '$req' não existe em ${repo:-(repo indefinido)} (nem como origin/$req). Rode git fetch nesse repo ou corrija a ref." >&2
      exit 2
    fi
    printf '%s %s\n' "$r" "$(git_ref_sha "$r" "$repo")"
  )" || exit 2
  ref="${out%% *}"; sha="${out#* }"
  if [[ "$ref" != "$req" ]]; then
    echo "[workers] $comp: ref '$req' resolvida como '$ref' (${sha:0:12})." >&2
  else
    echo "[workers] $comp: ref '$ref' (${sha:0:12})." >&2
  fi
  printf '%s %s\n' "$ref" "$sha"
}

resolve_refs() {
  local out
  if [[ -n "$REQ_REF" ]]; then
    out="$(resolve_ref api "$REQ_REF")" || exit 2
    API_REF="${out%% *}"; API_SHA="${out#* }"
  fi
  if [[ -n "$REQ_FRONT_REF" ]]; then
    out="$(resolve_ref web "$REQ_FRONT_REF")" || exit 2
    FRONT_REF="${out%% *}"; FRONT_SHA="${out#* }"
  fi
}

# Versão do Flyway de cada worker 2..N tem de ser a mesma do w1: API de outra branch
# no worker (ex.: main sem --ref) migra o banco para outra versão e a matriz fica
# inválida. Chamado depois de os workers subirem, antes de qualquer flow.
check_flyway() {
  local n="$1" v1 vk k rc=0
  v1="$( worker_scope 1; flyway_version )"
  for ((k = 2; k <= n; k++)); do
    vk="$( worker_scope "$k"; flyway_version )"
    if [[ -z "$v1" || "$vk" != "$v1" ]]; then
      echo "[workers] ERRO: Flyway divergente: w1=V${v1:-?} w$k=V${vk:-?} (API de branches diferentes?). Use --ref/--front-ref ou suba todos na mesma ref." >&2
      rc=1
    else
      echo "[workers] Flyway w$k=V$vk igual ao w1."
    fi
  done
  return "$rc"
}

up_worker() {
  K="$1"
  (
    if (( PORTLESS_MODE == 1 )); then
      e2e_portless_ensure_proxy || exit 1
    fi
    worker_scope "$K"
    mkdir -p "$E2E_RUNS_DIR"
    echo "[workers] === w$K: db=$E2E_DB_NAME api=:$E2E_API_PORT proxy=:$E2E_PROXY_PORT web=:$E2E_WEB_PORT runs=${E2E_RUNS_DIR#"$E2E_ROOT"/}${API_REF:+ ref=$API_REF}${FRONT_REF:+ front-ref=$FRONT_REF}$([[ "$E2E_PORTLESS" == 1 ]] && echo " sessao=$E2E_SESSION web=$(e2e_web_url)") ==="
    bash "$SCRIPTS/db-create-worker.sh" "$E2E_DB_NAME" | grep -v '^\[db-create-worker\] para usar' || true
    # Bucket das fotos do worker (F2/WORKS-118): um gateway para todos, um bucket por
    # worker — mesmo isolamento do banco. O api-start.sh reconfere de forma idempotente;
    # com E2E_PHOTOS_STORAGE=0 não há gateway (a API sobe sem storage).
    if [[ "$E2E_PHOTOS_STORAGE" == "1" ]]; then
      bash "$SCRIPTS/s3-bucket.sh" "$E2E_S3_BUCKET" | grep -v '^\[s3-bucket\] para usar' || true
    else
      echo "[workers] w$K: E2E_PHOTOS_STORAGE=0 — sem bucket S3 das fotos."
    fi
    # Workers já saudáveis foram conferidos antes (pré-checagem): aqui só sobe.
    ensure_component api E2E_API_PORT api_healthy "$SCRIPTS/api-start.sh" ${API_REF:+--ref "$API_REF"}
    ensure_component proxy E2E_PROXY_PORT proxy_healthy "$SCRIPTS/proxy-start.sh"
    ensure_component web E2E_WEB_PORT web_healthy "$SCRIPTS/web-start.sh" ${FRONT_REF:+--ref "$FRONT_REF"}
    if [[ -n "$API_REF$FRONT_REF" ]]; then
      verify_worker_ref "$K" >/dev/null || exit 1
    fi
    echo "[workers] w$K pronto$([[ "$E2E_PORTLESS" == 1 ]] && echo " em $(e2e_web_url)")."
  )
}

# --ref/--front-ref podem vir em qualquer posição; o resto segue posicional.
REQ_REF="${E2E_API_REF:-}"
REQ_FRONT_REF="${E2E_FRONT_REF:-}"
ONLY_UP=0
POS=()
need_val() { [[ -n "$2" ]] || { echo "[workers] ERRO: $1 exige um valor (branch, tag ou commit)." >&2; exit 2; }; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --ref)         need_val "$1" "${2:-}"; REQ_REF="$2"; shift 2 ;;
    --ref=*)       REQ_REF="${1#--ref=}"; need_val --ref "$REQ_REF"; shift ;;
    --front-ref)   need_val "$1" "${2:-}"; REQ_FRONT_REF="$2"; shift 2 ;;
    --front-ref=*) REQ_FRONT_REF="${1#--front-ref=}"; need_val --front-ref "$REQ_FRONT_REF"; shift ;;
    --only-up)     ONLY_UP=1; shift ;;
    *) POS+=("$1"); shift ;;
  esac
done
set -- "${POS[@]}"
API_REF=""; API_SHA=""; FRONT_REF=""; FRONT_SHA=""

[[ $# -ge 1 ]] || usage
case "$1" in
  -h|--help) usage ;;
  --env)
    [[ $# -eq 2 ]] || usage
    validate_k "$2"; worker_env "$2"; exit 0 ;;
  --check)
    [[ $# -eq 2 ]] || usage
    validate_k "$2"; worker_healthy "$2"; exit $? ;;
  --verify-ref)
    [[ $# -le 2 && -n "$REQ_REF$REQ_FRONT_REF" ]] || usage
    [[ $# -eq 2 ]] && validate_k "$2"
    resolve_refs
    verify_worker_ref "${2:-}" "$ONLY_UP"; exit $? ;;
  --components)
    [[ $# -eq 2 ]] || usage
    validate_k "$2"
    (
      worker_scope "$2"
      up=()
      api_healthy && up+=(api)
      proxy_healthy && up+=(proxy)
      web_healthy && up+=(web)
      echo "${up[*]}"
    )
    exit 0 ;;
  --check-flyway)
    [[ $# -eq 2 ]] || usage
    validate_k "$2"
    unset E2E_RUNS_DIR E2E_DB_NAME E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_STORAGE_NAMESPACE
    check_flyway "$2"; exit $? ;;
esac
[[ $# -eq 1 ]] || usage
N="$1"
validate_k "$N"

# As variáveis do chamador (ex.: um shell com E2E_RUNS_DIR de outro worker) não podem
# vazar para a stack: cada worker recebe a tabela completa via worker_env (no modo
# portless, exporta também E2E_WORKER e as portas efêmeras de ports.env).
unset E2E_RUNS_DIR E2E_DB_NAME E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_STORAGE_NAMESPACE E2E_WAHA_PORT E2E_WORKER

# Com --ref/--front-ref: valida as refs e confere TODA stack já de pé (w1 + workers
# saudáveis) antes de subir qualquer coisa — sem meia matriz numa ref errada.
resolve_refs
report_w1
if [[ -n "$API_REF$FRONT_REF" ]]; then
  ref_errors=0
  verify_worker_ref 1 || ref_errors=1
  for ((k = 2; k <= N; k++)); do
    verify_worker_ref "$k" 1 || ref_errors=1
  done
  if (( ref_errors != 0 )); then
    echo "[workers] ERRO: stack(s) acima rodando em outra ref. Nada foi subido nem derrubado. Worker k>=2: workers-down.sh --only <k>. w1: api-stop.sh/web-stop.sh e api-start.sh/web-start.sh --ref <ref>." >&2
    exit 1
  fi
fi
start=$(date +%s)
for ((k = 2; k <= N; k++)); do
  up_worker "$k"
done
if (( N >= 2 )); then
  check_flyway "$N" || exit 1
fi
echo "[workers] $N worker(s) prontos em $(( $(date +%s) - start ))s."
if (( PORTLESS_MODE )); then
  echo "[workers] sessão portless: $E2E_SESSION (teardown das rotas: workers-down.sh; nunca portless clean/proxy stop)"
fi
