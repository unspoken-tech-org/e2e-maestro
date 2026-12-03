#!/usr/bin/env bash
# Sobe a stack E2E completa (Postgres + API + proxy + Flutter Web) a partir de
# worktrees git isolados de branches/tags/commits do backend e do front, sem
# tocar na branch nem nos arquivos não commitados de API_DIR/FRONT_DIR.
#
# Uso:
#   bash e2e-maestro/scripts/stack-up.sh
#   bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature
#   bash e2e-maestro/scripts/stack-up.sh --api-branch feat/back --front-branch feat/front
#   bash e2e-maestro/scripts/stack-up.sh --no-fetch --api-branch origin/main
#   bash e2e-maestro/scripts/stack-up.sh --jobs 2
#   bash e2e-maestro/scripts/stack-up.sh --waha mock
#
# Flags:
#   --branch <ref>        ref (branch/tag/commit) usada na API e no front
#   --api-branch <ref>    ref do workshop_rest_api (default origin/main)
#   --front-branch <ref>  ref do flutter-workshop-front (default origin/main)
#   --jobs <N>            sobe também os workers w2..wN (N = 1..3, default 1)
#   --waha <modo>         none|mock (default none): com mock sobe o Fake WAHA local
#                         em E2E_WAHA_PORT (3010) e liga WHATSAPP_PROVIDER=waha na API
#   --no-fetch            não roda `git fetch origin` nos repositórios base
#   -h, --help            mostra esta ajuda
#
# As worktrees ficam em .runs/worktrees/{api,front} (detached HEAD) e o estado
# da stack ativa em .runs/stack.env. Teardown: bash e2e-maestro/scripts/stack-down.sh
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

SCRIPTS="$E2E_ROOT/scripts"
STACK_RUNS_DIR="$E2E_ROOT/.runs"
STACK_STATE="$STACK_RUNS_DIR/stack.env"
WORKTREES_DIR="$STACK_RUNS_DIR/worktrees"
API_WT="$WORKTREES_DIR/api"
FRONT_WT="$WORKTREES_DIR/front"
DEFAULT_REF="origin/main"

# A stack canônica é sempre a do Worker 1 (`.runs`), mesmo que o chamador tenha
# exportado E2E_RUNS_DIR de outro worker: stack.env e worktrees têm endereço fixo.
export E2E_RUNS_DIR="$STACK_RUNS_DIR"
RUNS_DIR="$STACK_RUNS_DIR"

usage() {
  sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

BRANCH_REF=""
API_REF=""
FRONT_REF=""
JOBS=1
DO_FETCH=1
WAHA_MODE="none"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --branch)
      [[ $# -ge 2 ]] || { echo "[stack] --branch exige um valor (branch, tag ou commit)." >&2; exit 2; }
      BRANCH_REF="$2"
      shift 2
      ;;
    --api-branch)
      [[ $# -ge 2 ]] || { echo "[stack] --api-branch exige um valor (branch, tag ou commit)." >&2; exit 2; }
      API_REF="$2"
      shift 2
      ;;
    --front-branch)
      [[ $# -ge 2 ]] || { echo "[stack] --front-branch exige um valor (branch, tag ou commit)." >&2; exit 2; }
      FRONT_REF="$2"
      shift 2
      ;;
    --jobs)
      [[ $# -ge 2 ]] || { echo "[stack] --jobs exige um valor (1..3)." >&2; exit 2; }
      JOBS="$2"
      shift 2
      ;;
    --waha)
      [[ $# -ge 2 ]] || { echo "[stack] --waha exige um valor (none|mock)." >&2; exit 2; }
      WAHA_MODE="$2"
      shift 2
      ;;
    --no-fetch)
      DO_FETCH=0
      shift
      ;;
    -h|--help) usage ;;
    *)
      echo "[stack] Flag desconhecida: $1" >&2
      usage
      ;;
  esac
done

if [[ ! "$JOBS" =~ ^[1-3]$ ]]; then
  echo "[stack] --jobs inválido: '$JOBS' (use 1, 2 ou 3)." >&2
  exit 2
fi

case "$WAHA_MODE" in
  none|mock) ;;
  *)
    echo "[stack] --waha inválido: '$WAHA_MODE' (use none ou mock)." >&2
    exit 2
    ;;
esac

# Precedência: a flag específica vence; --branch preenche o lado que ficou vazio.
API_REF="${API_REF:-${BRANCH_REF:-$DEFAULT_REF}}"
FRONT_REF="${FRONT_REF:-${BRANCH_REF:-$DEFAULT_REF}}"

if [[ -e "$STACK_STATE" ]]; then
  echo "[stack] ERRO: já existe uma stack registrada em $STACK_STATE." >&2
  echo "[stack]       Derrube a atual antes de subir outra: bash $SCRIPTS/stack-down.sh" >&2
  exit 1
fi

absolute_dir() {
  local label="$1" dir="$2" candidate
  if [[ -z "$dir" ]]; then
    echo "[stack] ERRO: $label não configurado (veja .env / .env.example)." >&2
    return 1
  fi
  if [[ "$dir" != /* ]]; then
    for candidate in "$dir" "$(dirname "$E2E_ROOT")/$dir" "$E2E_ROOT/$dir"; do
      if [[ -d "$candidate" ]]; then
        dir="$candidate"
        break
      fi
    done
  fi
  if [[ ! -d "$dir" ]]; then
    echo "[stack] ERRO: $label não é um diretório: $dir" >&2
    return 1
  fi
  (cd "$dir" && pwd -P)
}

require_git_repo() {
  local label="$1" dir="$2"
  if ! git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    echo "[stack] ERRO: $label não é um repositório git: $dir" >&2
    return 1
  fi
}

API_BASE="$(absolute_dir "API_DIR" "$API_DIR")"
FRONT_BASE="$(absolute_dir "FRONT_DIR" "$FRONT_DIR")"
require_git_repo "API_DIR" "$API_BASE"
require_git_repo "FRONT_DIR" "$FRONT_BASE"

if (( DO_FETCH == 1 )); then
  echo "[stack] git fetch origin (API: $API_BASE)..."
  git -C "$API_BASE" fetch origin
  echo "[stack] git fetch origin (front: $FRONT_BASE)..."
  git -C "$FRONT_BASE" fetch origin
fi

# Resolve a ref para um commit. Depois do fetch, nomes curtos ("main",
# "feat/x") preferem o remoto; refs já prefixadas e SHAs são usados como vieram.
resolve_ref() {
  local label="$1" repo="$2" ref="$3" candidate sha
  local -a candidates=()
  if [[ "$ref" == origin/* ]]; then
    candidates=("$ref")
  elif [[ "$ref" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
    candidates=("$ref")
  else
    candidates=("origin/$ref" "$ref")
  fi
  for candidate in "${candidates[@]}"; do
    if sha="$(git -C "$repo" rev-parse --verify --quiet "${candidate}^{commit}")"; then
      printf '%s\n' "$sha"
      return 0
    fi
  done
  echo "[stack] ERRO: ref '$ref' não encontrada em $label ($repo)." >&2
  echo "[stack]       Use uma branch/tag/commit existente ou remova --no-fetch." >&2
  return 1
}

API_SHA="$(resolve_ref "API" "$API_BASE" "$API_REF")"
FRONT_SHA="$(resolve_ref "front" "$FRONT_BASE" "$FRONT_REF")"

# Falha cedo (antes de criar worktrees/estado) se as portas da stack já estão em uso.
check_ports_free() {
  local k env_out var port
  for ((k = 1; k <= JOBS; k++)); do
    env_out="$(bash "$SCRIPTS/workers-up.sh" --env "$k")"
    for var in E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT; do
      port="$(sed -n "s/^export $var=//p" <<<"$env_out")"
      if port_in_use "$port"; then
        echo "[stack] ERRO: porta $port ($var do w$k) já está ocupada." >&2
        echo "[stack]       Derrube a stack anterior antes: bash $SCRIPTS/stack-down.sh" >&2
        exit 1
      fi
    done
  done
  if [[ "$WAHA_MODE" == "mock" ]] && port_in_use "$E2E_WAHA_PORT"; then
    echo "[stack] ERRO: porta $E2E_WAHA_PORT (Fake WAHA) já está ocupada." >&2
    echo "[stack]       Derrube o mock antes: bash $SCRIPTS/waha-mock-stop.sh" >&2
    exit 1
  fi
}
check_ports_free

STARTED_DB=0
STARTED_WAHA=0
STARTED_API=0
STARTED_PROXY=0
STARTED_WEB=0
STARTED_WORKERS=0
DB_PREEXISTING=0

if command -v docker >/dev/null 2>&1 &&
  docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'e2e-maestro-db'; then
  DB_PREEXISTING=1
fi

remove_worktree_path() {
  local repo="$1" wt="$2"
  if git -C "$repo" worktree list --porcelain 2>/dev/null | grep -Fxq "worktree $wt"; then
    git -C "$repo" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
  elif [[ -d "$wt" ]]; then
    rm -rf "$wt"
  fi
  git -C "$repo" worktree prune >/dev/null 2>&1 || true
}

prepare_worktree() {
  local label="$1" repo="$2" wt="$3" sha="$4" ref="$5"
  mkdir -p "$WORKTREES_DIR"
  if [[ -e "$wt" ]]; then
    echo "[stack] limpando worktree anterior de $label ($wt)..."
    remove_worktree_path "$repo" "$wt"
  fi
  echo "[stack] criando worktree de $label: $ref @ ${sha:0:12} -> $wt"
  git -C "$repo" worktree add --detach "$wt" "$sha" >/dev/null
}

write_state() {
  local created tmp
  created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  tmp="$STACK_STATE.tmp.$$"
  {
    printf '# Stack E2E ativa — gerado por scripts/stack-up.sh em %s\n' "$created"
    printf 'STACK_CREATED_AT=%q\n' "$created"
    printf 'STACK_RUNS_DIR=%q\n' "$STACK_RUNS_DIR"
    printf 'STACK_JOBS=%q\n' "$JOBS"
    printf 'WAHA_MODE=%q\n' "$WAHA_MODE"
    if [[ "$WAHA_MODE" == "mock" ]]; then
      printf 'WAHA_PORT=%q\n' "$E2E_WAHA_PORT"
      printf 'WAHA_BASE_URL=%q\n' "http://127.0.0.1:$E2E_WAHA_PORT"
      printf 'WAHA_SESSION=%q\n' "$E2E_WAHA_SESSION"
    fi
    printf 'API_BASE_DIR=%q\n' "$API_BASE"
    printf 'API_BRANCH=%q\n' "$API_REF"
    printf 'API_SHA=%q\n' "$API_SHA"
    printf 'API_DIR=%q\n' "$API_WT"
    printf 'API_WORKTREE=%q\n' "$API_WT"
    printf 'FRONT_BASE_DIR=%q\n' "$FRONT_BASE"
    printf 'FRONT_BRANCH=%q\n' "$FRONT_REF"
    printf 'FRONT_SHA=%q\n' "$FRONT_SHA"
    printf 'FRONT_DIR=%q\n' "$FRONT_WT"
    printf 'FRONT_WORKTREE=%q\n' "$FRONT_WT"
  } >"$tmp"
  mv "$tmp" "$STACK_STATE"
}

rollback() {
  local rc="${1:-$?}"
  trap - ERR
  set +e
  echo "[stack] ERRO na subida (exit=$rc); revertendo o que já foi iniciado..." >&2
  if (( STARTED_WORKERS == 1 )); then
    bash "$SCRIPTS/workers-down.sh" "$JOBS" >/dev/null 2>&1
  fi
  if (( STARTED_WEB == 1 )); then
    bash "$SCRIPTS/web-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_PROXY == 1 )); then
    bash "$SCRIPTS/proxy-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_API == 1 )); then
    bash "$SCRIPTS/api-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_WAHA == 1 )); then
    bash "$SCRIPTS/waha-mock-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_DB == 1 && DB_PREEXISTING == 0 )); then
    bash "$SCRIPTS/db-down.sh" >/dev/null 2>&1
  fi
  remove_worktree_path "$API_BASE" "$API_WT"
  remove_worktree_path "$FRONT_BASE" "$FRONT_WT"
  rm -f "$STACK_STATE"
  echo "[stack] rollback concluído." >&2
  exit "$rc"
}
trap rollback ERR
trap 'rollback 130' INT TERM

mkdir -p "$RUNS_DIR"
prepare_worktree "API" "$API_BASE" "$API_WT" "$API_SHA" "$API_REF"
prepare_worktree "front" "$FRONT_BASE" "$FRONT_WT" "$FRONT_SHA" "$FRONT_REF"
write_state

# Os scripts de componente honram API_DIR/FRONT_DIR vindos do ambiente (lib.sh
# preserva esses overrides), então workers-up.sh também sobe a partir das worktrees.
export API_DIR="$API_WT"
export FRONT_DIR="$FRONT_WT"

# As flags são marcadas ANTES de cada subida: se o comando falhar no meio, o
# rollback também limpa o que ele chegou a iniciar (processo/container parcial).
echo "[stack] subindo Postgres (tmpfs, porta $E2E_DB_PORT)..."
STARTED_DB=1
bash "$SCRIPTS/db-up.sh"

if [[ "$WAHA_MODE" == "mock" ]]; then
  echo "[stack] subindo Fake WAHA (porta $E2E_WAHA_PORT, sessão $E2E_WAHA_SESSION)..."
  STARTED_WAHA=1
  bash "$SCRIPTS/waha-mock-start.sh"
  # api-start.sh repassa estas variáveis ao bootRun; workers 2..N herdam o mesmo
  # mock (um número de WhatsApp só pode estar conectado em uma sessão por vez).
  export WHATSAPP_NOTIFICATIONS_ENABLED=true
  export WHATSAPP_PROVIDER=waha
  export WAHA_BASE_URL="http://127.0.0.1:$E2E_WAHA_PORT"
  export WAHA_SESSION="$E2E_WAHA_SESSION"
  export WAHA_API_KEY="$E2E_WAHA_API_KEY"
fi

echo "[stack] subindo API ($API_REF @ ${API_SHA:0:12})..."
STARTED_API=1
bash "$SCRIPTS/api-start.sh" "$API_WT"

echo "[stack] subindo proxy de falhas (porta $E2E_PROXY_PORT -> API $E2E_API_PORT)..."
STARTED_PROXY=1
bash "$SCRIPTS/proxy-start.sh"

echo "[stack] subindo Flutter Web ($FRONT_REF @ ${FRONT_SHA:0:12})..."
STARTED_WEB=1
bash "$SCRIPTS/web-start.sh" "$FRONT_WT"

if (( JOBS > 1 )); then
  echo "[stack] subindo workers 2..$JOBS (mesmas worktrees, portas isoladas)..."
  STARTED_WORKERS=1
  bash "$SCRIPTS/workers-up.sh" "$JOBS"
fi

trap - ERR INT TERM

worker_port() {
  local k="$1" comp="$2" env_out api proxy web
  env_out="$(bash "$SCRIPTS/workers-up.sh" --env "$k")"
  api="$(sed -n 's/^export E2E_API_PORT=//p' <<<"$env_out")"
  proxy="$(sed -n 's/^export E2E_PROXY_PORT=//p' <<<"$env_out")"
  web="$(sed -n 's/^export E2E_WEB_PORT=//p' <<<"$env_out")"
  case "$comp" in
    api) printf '%s\n' "$api" ;;
    proxy) printf '%s\n' "$proxy" ;;
    web) printf '%s\n' "$web" ;;
  esac
}

print_summary() {
  local k runs_rel
  echo
  echo "=== STACK E2E ATIVA (jobs=$JOBS) ==="
  printf '  %-10s %s @ %s\n' "API" "$API_REF" "${API_SHA:0:12}"
  printf '  %-10s %s @ %s\n' "front" "$FRONT_REF" "${FRONT_SHA:0:12}"
  printf '  %-10s %s\n' "worktree" "${API_WT#"$E2E_ROOT"/} (API)"
  printf '  %-10s %s\n' "" "${FRONT_WT#"$E2E_ROOT"/} (front)"
  printf '  %-10s %s:%s (%s, tmpfs)\n' "Postgres" "$E2E_DB_HOST" "$E2E_DB_PORT" "$E2E_DB_NAME"
  if [[ "$WAHA_MODE" == "mock" ]]; then
    printf '  %-10s %s (sessão %s, mock; controle em /_mock/*)\n' \
      "Fake WAHA" "http://127.0.0.1:$E2E_WAHA_PORT" "$E2E_WAHA_SESSION"
  fi
  printf '  %-10s %s\n' "estado" "${STACK_STATE#"$E2E_ROOT"/}"
  echo
  printf '  %-6s %-22s %-22s %-22s %s\n' "worker" "API" "proxy" "Flutter Web" "logs"
  for ((k = 1; k <= JOBS; k++)); do
    if (( k == 1 )); then
      runs_rel=".runs"
    else
      runs_rel=".runs/w$k"
    fi
    printf '  %-6s %-22s %-22s %-22s %s\n' \
      "w$k" \
      "http://127.0.0.1:$(worker_port "$k" api)" \
      "http://127.0.0.1:$(worker_port "$k" proxy)" \
      "http://localhost:$(worker_port "$k" web)" \
      "$runs_rel/{api,proxy,web}.log"
  done
  echo
  echo "Próximos passos:"
  echo "  bash $SCRIPTS/db-seed.sh --reset"
  echo "  bash $SCRIPTS/run-flow.sh $E2E_ROOT/flows/smoke_customers.yaml"
  if [[ "$WAHA_MODE" == "mock" ]]; then
    echo "  curl -s http://127.0.0.1:$E2E_WAHA_PORT/_mock/messages  # envios registrados"
    echo "  curl -s -X POST -H 'Content-Type: application/json' \\"
    echo "       -d '{\"status\":\"WORKING\"}' http://127.0.0.1:$E2E_WAHA_PORT/_mock/state"
  fi
  echo "  bash $SCRIPTS/stack-procs.sh list"
  echo "  bash $SCRIPTS/stack-down.sh"
}

print_summary
