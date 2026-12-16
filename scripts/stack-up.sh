#!/usr/bin/env bash
# Sobe a stack E2E (Postgres tmpfs + S3 de fotos + API + proxy de falhas) a partir
# de uma worktree git isolada da ref pedida do backend, sem tocar na branch nem
# nos arquivos não commitados de API_DIR.
#
# Uso:
#   bash workshop-e2e-stack/scripts/stack-up.sh
#   bash workshop-e2e-stack/scripts/stack-up.sh --branch feat/minha-feature
#   bash workshop-e2e-stack/scripts/stack-up.sh --api-branch origin/main --no-fetch
#   bash workshop-e2e-stack/scripts/stack-up.sh --waha mock
#   bash workshop-e2e-stack/scripts/stack-up.sh --waha real \
#     --whatsapp-redirect-to 5511987654321
#   bash workshop-e2e-stack/scripts/stack-up.sh --dry-run --waha real
#   bash workshop-e2e-stack/scripts/stack-up.sh --waha mock --waha-status WORKING
#   bash workshop-e2e-stack/scripts/stack-up.sh --extra-origin http://localhost:5173
#
# Flags:
#   --branch <ref>        ref (branch/tag/commit) usada na API (atalho de --api-branch)
#   --api-branch <ref>    ref do workshop_rest_api (default origin/main)
#   --waha <modo>         none|mock|real (default none): mock sobe o Fake WAHA
#                         local; real sobe o container WAHA em Docker. Nos dois
#                         casos liga WHATSAPP_PROVIDER=waha na API.
#   --whatsapp-redirect-to <numero>
#                         trava de dev: todo envio vai para este número de teste
#                         (vence a allowlist; default WHATSAPP_DEV_REDIRECT_TO)
#   --whatsapp-allowlist <csv>
#                         trava de dev: só entrega para estes números
#                         (default WHATSAPP_DEV_ALLOWLIST)
#   --waha-status <STATUS>
#                         com --waha mock, aplica POST /_mock/state {"status":...}
#                         logo após subir o mock (ex.: WORKING). Sem a flag o mock
#                         fica no estado inicial dele.
#   --extra-origin <url>  origem extra no CORS_ALLOWED_ORIGINS da API (repetível;
#                         além das portas web padrão da stack)
#   --dry-run             valida as flags e imprime a configuração, sem subir nada
#   --no-fetch            não roda `git fetch origin` no repositório base
#   -h, --help            mostra esta ajuda
#
# A worktree fica em .runs/worktrees/api (detached HEAD) e o estado da stack ativa
# em .runs/stack.env. Teardown: bash workshop-e2e-stack/scripts/stack-down.sh
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

SCRIPTS="$E2E_ROOT/scripts"
STACK_RUNS_DIR="$E2E_ROOT/.runs"
STACK_STATE="$STACK_RUNS_DIR/stack.env"
WORKTREES_DIR="$STACK_RUNS_DIR/worktrees"
API_WT="$WORKTREES_DIR/api"
DEFAULT_REF="origin/main"

# A stack canônica é sempre a do Worker 1 (`.runs`), mesmo que o chamador tenha
# exportado E2E_RUNS_DIR de outra sessão: stack.env e worktrees têm endereço fixo.
export E2E_RUNS_DIR="$STACK_RUNS_DIR"
RUNS_DIR="$STACK_RUNS_DIR"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0" >&2
  exit 2
}

BRANCH_REF=""
API_REF=""
DO_FETCH=1
DRY_RUN=0
WAHA_MODE="none"
WAHA_REDIRECT_TO="${WHATSAPP_DEV_REDIRECT_TO:-}"
WAHA_ALLOWLIST="${WHATSAPP_DEV_ALLOWLIST:-}"
WAHA_STATUS=""
EXTRA_ORIGINS=()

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
    --waha)
      [[ $# -ge 2 ]] || { echo "[stack] --waha exige um valor (none|mock|real)." >&2; exit 2; }
      WAHA_MODE="$2"
      shift 2
      ;;
    --whatsapp-redirect-to)
      [[ $# -ge 2 ]] || { echo "[stack] --whatsapp-redirect-to exige um número." >&2; exit 2; }
      WAHA_REDIRECT_TO="$2"
      shift 2
      ;;
    --whatsapp-allowlist)
      [[ $# -ge 2 ]] || { echo "[stack] --whatsapp-allowlist exige uma lista CSV de números." >&2; exit 2; }
      WAHA_ALLOWLIST="$2"
      shift 2
      ;;
    --waha-status)
      [[ $# -ge 2 ]] || { echo "[stack] --waha-status exige um status (ex.: WORKING)." >&2; exit 2; }
      WAHA_STATUS="$2"
      shift 2
      ;;
    --extra-origin)
      [[ $# -ge 2 ]] || { echo "[stack] --extra-origin exige uma URL (ex.: http://localhost:5173)." >&2; exit 2; }
      EXTRA_ORIGINS+=("$2")
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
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

case "$WAHA_MODE" in
  none|mock|real) ;;
  *)
    echo "[stack] --waha inválido: '$WAHA_MODE' (use none, mock ou real)." >&2
    exit 2
    ;;
esac

if [[ -n "$WAHA_STATUS" ]]; then
  WAHA_STATUS="${WAHA_STATUS^^}"
  if [[ ! "$WAHA_STATUS" =~ ^[A-Z_]+$ ]]; then
    echo "[stack] --waha-status inválido: '$WAHA_STATUS' (ex.: WORKING, SCAN_QR_CODE, STOPPED)." >&2
    exit 2
  fi
  if [[ "$WAHA_MODE" != "mock" ]]; then
    echo "[stack] --waha-status só vale com --waha mock." >&2
    exit 2
  fi
fi

CORS_EXTRA=""
for _origin in "${EXTRA_ORIGINS[@]}"; do
  if [[ ! "$_origin" =~ ^https?://[^,[:space:]/]+$ ]]; then
    echo "[stack] --extra-origin inválida: '$_origin' (use esquema://host[:porta], sem barra final)." >&2
    exit 2
  fi
  CORS_EXTRA+="${CORS_EXTRA:+,}$_origin"
done
unset _origin

# Mesma normalização do WhatsAppPhoneNormalizer do backend: DDD + 8/9 dígitos
# (com ou sem 55). Validar aqui evita descobrir uma trava inválida só no boot.
canonical_whatsapp_digits() {
  local digits="$1"
  digits="${digits//[^0-9]/}"
  digits="${digits#"${digits%%[!0]*}"}"
  if [[ ${#digits} -eq 10 || ${#digits} -eq 11 ]]; then
    digits="55$digits"
  fi
  if [[ ${#digits} -eq 12 || ${#digits} -eq 13 ]] && [[ "$digits" == 55* ]]; then
    printf '%s\n' "$digits"
    return 0
  fi
  return 1
}

GUARD_REDIRECT=""
GUARD_ALLOWLIST=""
GUARD_ALLOWLIST_COUNT=0
if [[ -n "$WAHA_REDIRECT_TO" ]]; then
  if ! GUARD_REDIRECT="$(canonical_whatsapp_digits "$WAHA_REDIRECT_TO")"; then
    echo "[stack] ERRO: --whatsapp-redirect-to inválido: '$WAHA_REDIRECT_TO'." >&2
    echo "[stack]       Use DDD + 8/9 dígitos (ex.: 11987654321) ou 55 + número." >&2
    exit 2
  fi
fi
if [[ -n "$WAHA_ALLOWLIST" ]]; then
  IFS=',' read -r -a _allow_entries <<<"$WAHA_ALLOWLIST"
  for _entry in "${_allow_entries[@]}"; do
    _entry="${_entry#"${_entry%%[![:space:]]*}"}"
    _entry="${_entry%"${_entry##*[![:space:]]}"}"
    [[ -n "$_entry" ]] || continue
    if ! _canonical="$(canonical_whatsapp_digits "$_entry")"; then
      echo "[stack] ERRO: --whatsapp-allowlist tem número inválido: '$_entry'." >&2
      echo "[stack]       Use DDD + 8/9 dígitos (ex.: 11987654321) ou 55 + número." >&2
      exit 2
    fi
    if [[ -n "$GUARD_ALLOWLIST" ]]; then
      GUARD_ALLOWLIST+=","
    fi
    GUARD_ALLOWLIST+="$_canonical"
    GUARD_ALLOWLIST_COUNT=$((GUARD_ALLOWLIST_COUNT + 1))
  done
  unset _allow_entries _entry _canonical
  if (( GUARD_ALLOWLIST_COUNT == 0 )); then
    echo "[stack] ERRO: --whatsapp-allowlist vazia." >&2
    exit 2
  fi
fi

# Precedência: a flag específica vence --branch.
API_REF="${API_REF:-${BRANCH_REF:-$DEFAULT_REF}}"

if (( DRY_RUN == 1 )); then
  echo "=== stack-up --dry-run (nada será iniciado) ==="
  printf '  %-26s %s\n' "API ref" "$API_REF"
  printf '  %-26s %s\n' "WAHA_MODE" "$WAHA_MODE"
  if [[ "$WAHA_MODE" == "none" ]]; then
    printf '  %-26s %s\n' "WHATSAPP_PROVIDER" "noop (desligado)"
  else
    printf '  %-26s %s\n' "WHATSAPP_PROVIDER" "waha"
    printf '  %-26s %s\n' "WAHA_BASE_URL" "http://127.0.0.1:$E2E_WAHA_PORT"
    printf '  %-26s %s\n' "WAHA_SESSION" "$E2E_WAHA_SESSION"
  fi
  if [[ "$WAHA_MODE" == "real" ]]; then
    printf '  %-26s %s\n' "WAHA_CONTAINER" "$E2E_WAHA_CONTAINER"
    printf '  %-26s %s\n' "WAHA_IMAGE" "$E2E_WAHA_IMAGE"
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
      printf '  %-26s %s\n' "docker" "disponível"
    else
      printf '  %-26s %s\n' "docker" "INDISPONÍVEL (necessário para --waha real)"
    fi
  fi
  printf '  %-26s %s\n' "WAHA status inicial" "${WAHA_STATUS:--}"
  printf '  %-26s %s\n' "CORS extra" "${CORS_EXTRA:--}"
  printf '  %-26s %s\n' "WHATSAPP_DEV_REDIRECT_TO" "${GUARD_REDIRECT:--}"
  printf '  %-26s %s\n' "WHATSAPP_DEV_ALLOWLIST" "${GUARD_ALLOWLIST:--}"
  if [[ -n "$GUARD_REDIRECT" ]]; then
    printf '  %-26s %s\n' "trava de dev" "redirect (todo envio vai para $GUARD_REDIRECT)"
  elif [[ -n "$GUARD_ALLOWLIST" ]]; then
    printf '  %-26s %s\n' "trava de dev" "allowlist ($GUARD_ALLOWLIST_COUNT número(s))"
  else
    printf '  %-26s %s\n' "trava de dev" "NENHUMA"
  fi
  if [[ "$WAHA_MODE" == "real" && -z "$GUARD_REDIRECT" && -z "$GUARD_ALLOWLIST" ]]; then
    echo "  AVISO: --waha real sem trava de dev pode enviar mensagens a clientes reais." >&2
  fi
  exit 0
fi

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
require_git_repo "API_DIR" "$API_BASE"

if (( DO_FETCH == 1 )); then
  echo "[stack] git fetch origin (API: $API_BASE)..."
  git -C "$API_BASE" fetch origin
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

# Falha cedo (antes de criar worktree/estado) se as portas da stack já estão em uso.
waha_real_container_running() {
  command -v docker >/dev/null 2>&1 &&
    [[ "$(docker container inspect -f '{{.State.Running}}' "$E2E_WAHA_CONTAINER" 2>/dev/null || true)" == "true" ]]
}

check_ports_free() {
  local var port
  for var in E2E_API_PORT E2E_PROXY_PORT; do
    port="${!var}"
    if port_in_use "$port"; then
      echo "[stack] ERRO: porta $port ($var) já está ocupada." >&2
      echo "[stack]       Derrube a stack anterior antes: bash $SCRIPTS/stack-down.sh" >&2
      exit 1
    fi
  done
  case "$WAHA_MODE" in
    mock)
      if port_in_use "$E2E_WAHA_PORT"; then
        echo "[stack] ERRO: porta $E2E_WAHA_PORT (Fake WAHA) já está ocupada." >&2
        echo "[stack]       Derrube o mock antes: bash $SCRIPTS/waha-mock-stop.sh" >&2
        exit 1
      fi
      ;;
    real)
      # Se o próprio container já está no ar, waha-real-start.sh o reaproveita;
      # qualquer outro processo na porta é conflito.
      if ! waha_real_container_running && port_in_use "$E2E_WAHA_PORT"; then
        echo "[stack] ERRO: porta $E2E_WAHA_PORT (WAHA real) já está ocupada." >&2
        echo "[stack]       Derrube o processo/container antes: bash $SCRIPTS/waha-real-stop.sh" >&2
        exit 1
      fi
      ;;
  esac
}
check_ports_free

STARTED_DB=0
STARTED_WAHA=0
STARTED_API=0
STARTED_PROXY=0
DB_PREEXISTING=0

if command -v docker >/dev/null 2>&1 &&
  [[ -n "$(docker ps --format '{{.Names}}' 2>/dev/null | grep -Fx 'workshop-e2e-stack-db' || true)" ]]; then
  DB_PREEXISTING=1
fi

remove_worktree_path() {
  local repo="$1" wt="$2"
  [[ -n "$wt" ]] || return 0
  if [[ "$(realpath -m "$wt")" != "$(realpath -m "$WORKTREES_DIR")"/* ]]; then
    return 0
  fi
  local worktrees
  worktrees="$(git -C "$repo" worktree list --porcelain 2>/dev/null || true)"
  if grep -Fxq "worktree $(realpath -m "$wt")" <<<"$worktrees"; then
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
    printf 'WAHA_MODE=%q\n' "$WAHA_MODE"
    printf 'WHATSAPP_DEV_REDIRECT_TO=%q\n' "$GUARD_REDIRECT"
    printf 'WHATSAPP_DEV_ALLOWLIST=%q\n' "$GUARD_ALLOWLIST"
    printf 'E2E_CORS_EXTRA_ORIGINS=%q\n' "$CORS_EXTRA"
    printf 'WAHA_START_STATUS=%q\n' "$WAHA_STATUS"
    case "$WAHA_MODE" in
      mock)
        printf 'WAHA_PORT=%q\n' "$E2E_WAHA_PORT"
        printf 'WAHA_BASE_URL=%q\n' "http://127.0.0.1:$E2E_WAHA_PORT"
        printf 'WAHA_SESSION=%q\n' "$E2E_WAHA_SESSION"
        ;;
      real)
        printf 'WAHA_CONTAINER=%q\n' "$E2E_WAHA_CONTAINER"
        printf 'WAHA_IMAGE=%q\n' "$E2E_WAHA_IMAGE"
        printf 'WAHA_VOLUME=%q\n' "$E2E_WAHA_VOLUME"
        printf 'WAHA_PORT=%q\n' "$E2E_WAHA_PORT"
        printf 'WAHA_BASE_URL=%q\n' "http://127.0.0.1:$E2E_WAHA_PORT"
        printf 'WAHA_SESSION=%q\n' "$E2E_WAHA_SESSION"
        ;;
    esac
    printf 'API_BASE_DIR=%q\n' "$API_BASE"
    printf 'API_BRANCH=%q\n' "$API_REF"
    printf 'API_SHA=%q\n' "$API_SHA"
    printf 'API_DIR=%q\n' "$API_WT"
    printf 'API_WORKTREE=%q\n' "$API_WT"
  } >"$tmp"
  mv "$tmp" "$STACK_STATE"
}

rollback() {
  local rc="${1:-$?}"
  trap - ERR
  set +e
  echo "[stack] ERRO na subida (exit=$rc); revertendo o que já foi iniciado..." >&2
  if (( STARTED_PROXY == 1 )); then
    bash "$SCRIPTS/proxy-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_API == 1 )); then
    bash "$SCRIPTS/api-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_WAHA == 1 )); then
    case "$WAHA_MODE" in
      real) bash "$SCRIPTS/waha-real-stop.sh" >/dev/null 2>&1 ;;
      mock) bash "$SCRIPTS/waha-mock-stop.sh" >/dev/null 2>&1 ;;
    esac
  fi
  if (( STARTED_DB == 1 && DB_PREEXISTING == 0 )); then
    bash "$SCRIPTS/db-down.sh" >/dev/null 2>&1
  fi
  remove_worktree_path "$API_BASE" "$API_WT"
  rm -f "$STACK_STATE"
  echo "[stack] rollback concluído." >&2
  exit "$rc"
}
trap rollback ERR
trap 'rollback 130' INT TERM

mkdir -p "$RUNS_DIR"
prepare_worktree "API" "$API_BASE" "$API_WT" "$API_SHA" "$API_REF"
write_state

export API_DIR="$API_WT"

echo "[stack] subindo Postgres (tmpfs, porta $E2E_DB_PORT) e gateway S3..."
STARTED_DB=1
bash "$SCRIPTS/db-up.sh"

export E2E_WAHA_MODE="$WAHA_MODE"
export WHATSAPP_DEV_REDIRECT_TO="$GUARD_REDIRECT"
export WHATSAPP_DEV_ALLOWLIST="$GUARD_ALLOWLIST"
export E2E_CORS_EXTRA_ORIGINS="$CORS_EXTRA"
if [[ "$WAHA_MODE" != "none" ]]; then
  export WHATSAPP_NOTIFICATIONS_ENABLED=true
  export WHATSAPP_PROVIDER=waha
  export WAHA_BASE_URL="http://127.0.0.1:$E2E_WAHA_PORT"
  export WAHA_SESSION="$E2E_WAHA_SESSION"
  export WAHA_API_KEY="$E2E_WAHA_API_KEY"
fi

if [[ "$WAHA_MODE" == "mock" ]]; then
  echo "[stack] subindo Fake WAHA (porta $E2E_WAHA_PORT, sessão $E2E_WAHA_SESSION)..."
  STARTED_WAHA=1
  bash "$SCRIPTS/waha-mock-start.sh"
  if [[ -n "$WAHA_STATUS" ]]; then
    waha_mock_apply_status "$WAHA_STATUS"
  fi
elif [[ "$WAHA_MODE" == "real" ]]; then
  if [[ -z "$GUARD_REDIRECT" && -z "$GUARD_ALLOWLIST" ]]; then
    echo
    echo "[stack] !!! ATENÇÃO: --waha real SEM trava de dev de WhatsApp !!!"
    echo "[stack]     Este WAHA conecta um número real e a API pode notificar clientes."
    echo "[stack]     Refaça com --whatsapp-redirect-to <seu-numero> (recomendado)"
    echo "[stack]     ou --whatsapp-allowlist <csv> antes de conectar o celular."
    echo
  fi
  echo "[stack] subindo WAHA real em Docker (127.0.0.1:$E2E_WAHA_PORT, container $E2E_WAHA_CONTAINER)..."
  STARTED_WAHA=1
  bash "$SCRIPTS/waha-real-start.sh" --port "$E2E_WAHA_PORT" --session "$E2E_WAHA_SESSION"
fi

echo "[stack] subindo API ($API_REF @ ${API_SHA:0:12})..."
STARTED_API=1
bash "$SCRIPTS/api-start.sh" "$API_WT"

echo "[stack] subindo proxy de falhas (porta $E2E_PROXY_PORT -> API $E2E_API_PORT)..."
STARTED_PROXY=1
bash "$SCRIPTS/proxy-start.sh"

trap - ERR INT TERM

print_summary() {
  echo
  echo "=== STACK E2E ATIVA ==="
  printf '  %-10s %s @ %s\n' "API" "$API_REF" "${API_SHA:0:12}"
  printf '  %-10s %s\n' "worktree" "${API_WT#"$E2E_ROOT"/}"
  printf '  %-10s %s:%s (%s, tmpfs)\n' "Postgres" "$E2E_DB_HOST" "$E2E_DB_PORT" "$E2E_DB_NAME"
  printf '  %-10s %s (bucket %s)\n' "S3 fotos" "$(e2e_s3_endpoint)" "$E2E_S3_BUCKET"
  printf '  %-10s %s\n' "proxy" "$(e2e_proxy_url)"
  if [[ "$WAHA_MODE" == "mock" ]]; then
    printf '  %-10s %s (sessão %s, mock; controle em /_mock/*)\n' \
      "Fake WAHA" "http://127.0.0.1:$E2E_WAHA_PORT" "$E2E_WAHA_SESSION"
  elif [[ "$WAHA_MODE" == "real" ]]; then
    printf '  %-10s %s (sessão %s, container %s)\n' \
      "WAHA real" "http://127.0.0.1:$E2E_WAHA_PORT" "$E2E_WAHA_SESSION" "$E2E_WAHA_CONTAINER"
  fi
  printf '  %-10s %s\n' "estado" "${STACK_STATE#"$E2E_ROOT"/}"
  if [[ "$WAHA_MODE" != "none" ]]; then
    if [[ -n "$GUARD_REDIRECT" ]]; then
      echo
      echo "  === TRAVA DE DEV ATIVA (WhatsApp) ==="
      echo "  Todo envio vai para o número de teste $GUARD_REDIRECT (redirect)."
      if [[ -n "$GUARD_ALLOWLIST" ]]; then
        echo "  A allowlist também foi informada, mas o redirect vence."
      fi
    elif [[ -n "$GUARD_ALLOWLIST" ]]; then
      echo
      echo "  === TRAVA DE DEV ATIVA (WhatsApp) ==="
      echo "  Só $GUARD_ALLOWLIST_COUNT número(s) da allowlist recebem mensagens."
    elif [[ "$WAHA_MODE" == "real" ]]; then
      echo
      echo "  !!! ALERTA: WAHA REAL SEM TRAVA DE DEV !!!"
      echo "  A API pode enviar WhatsApp para clientes reais. Derrube a stack e"
      echo "  suba de novo com --whatsapp-redirect-to <seu-numero>."
    fi
  fi
  echo
  echo "Próximos passos:"
  echo "  bash $SCRIPTS/db-seed.sh --reset"
  echo "  bash $SCRIPTS/doctor.sh"
  echo "  # Patrol (do checkout do flutter-workshop-front):"
  echo "  #   E2E_DIR=$E2E_ROOT bash scripts/patrol/run.sh linux <grupos>"
  if [[ "$WAHA_MODE" == "mock" ]]; then
    echo "  curl -s http://127.0.0.1:$E2E_WAHA_PORT/_mock/messages  # envios registrados"
    echo "  curl -s -X POST -H 'Content-Type: application/json' \\"
    echo "       -d '{\"status\":\"WORKING\"}' http://127.0.0.1:$E2E_WAHA_PORT/_mock/state"
  fi
  echo "  bash $SCRIPTS/stack-procs.sh list"
  echo "  bash $SCRIPTS/stack-down.sh"
}

print_summary
