#!/usr/bin/env bash
# Bootstrap único da suíte paralela em worktrees (WORKS-73).
#
# Elimina o boilerplate de subir o Worker 1 à mão antes de `run-suite.sh --jobs N` e
# derrubar tudo depois: checa o banco compartilhado, sobe SÓ os componentes do w1 que
# faltam (api/proxy/web) apontando para as worktrees de API/Front, roda a suíte e, no
# EXIT, para SÓ o que esta execução subiu — um w1 pré-existente nunca é derrubado.
#
# Uso:
#   bash e2e-maestro/scripts/run-matrix.sh --jobs 4
#   bash e2e-maestro/scripts/run-matrix.sh --jobs 4 \
#     --api-dir ../workshop_rest_api --front-dir ../flutter-workshop-front
#   bash e2e-maestro/scripts/run-matrix.sh --session works-73 --jobs 3 base A
#   bash e2e-maestro/scripts/run-matrix.sh --dry-run --jobs 4
#   bash e2e-maestro/scripts/run-matrix.sh --keep-w1 --jobs 4
#   bash e2e-maestro/scripts/run-matrix.sh --jobs 4 -- --ref feature/x base F
#
# Flags:
#   --api-dir DIR     exporta API_DIR (worktree da API; o diretório precisa existir)
#   --front-dir DIR   exporta FRONT_DIR (worktree do front; o diretório precisa existir)
#   --session ID      exporta E2E_SESSION_ID (isola as rotas portless desta execução)
#   --jobs N          workers do run-suite.sh (1..6, default 4)
#   --web-mode MODE   profile|dev (default profile; exporta E2E_WEB_MODE)
#   --keep-w1         não derruba no EXIT os componentes do w1 que este comando subiu
#   --dry-run         repassa --dry-run ao run-suite.sh: não toca no w1 nem no banco
#   -h, --help        mostra esta ajuda
#
# Qualquer outro argumento (grupos, --ref, --front-ref, --keep-workers, --list, ...)
# vai intacto para o run-suite.sh — inclusive tudo que vier depois de `--`.
# `--ref`/`--front-ref` são conferidos pelo run-suite.sh contra o w1 já no ar: para
# rodar a matriz numa ref, suba o w1 com `api-start.sh --ref <ref>` antes (ou deixe
# este wrapper subir e o run-suite.sh recusa, sem rodar flow nenhum).
#
# Banco: este wrapper NUNCA roda db-up.sh, db-down.sh, db-recreate.sh ou stack-down.sh
# — o container `e2e-maestro-db` é compartilhado e fica fora do ciclo de vida daqui.
# Banco inacessível = falha cedo pedindo `bash e2e-maestro/scripts/db-up.sh`.
#
# Testes offline (scripts/test-run-matrix.sh): `E2E_MATRIX_SCRIPTS_DIR` aponta para uma
# pasta de stubs (api/proxy/web start+stop, run-suite.sh e um lib.sh com
# `e2e_api_healthy`/`e2e_proxy_healthy`/`e2e_web_healthy`/`e2e_psql`);
# `E2E_MATRIX_SKIP_HEALTH=1` trata todo componente como fora do ar, sem sondar nada.
set -euo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS_DIR="${E2E_MATRIX_SCRIPTS_DIR:-$E2E_ROOT/scripts}"

usage() {
  cat <<'USAGE'
Uso: run-matrix.sh [flags] [--] [args do run-suite.sh]

Flags:
  --api-dir DIR     exporta API_DIR (worktree da API; o diretório precisa existir)
  --front-dir DIR   exporta FRONT_DIR (worktree do front; o diretório precisa existir)
  --session ID      exporta E2E_SESSION_ID (isola as rotas portless desta execução)
  --jobs N          workers do run-suite.sh (1..6, default 4)
  --web-mode MODE   profile|dev (default profile; exporta E2E_WEB_MODE)
  --keep-w1         não derruba no EXIT os componentes do w1 que este comando subiu
  --dry-run         repassa --dry-run ao run-suite.sh: não toca no w1 nem no banco
  -h, --help        mostra esta ajuda

Exemplos:
  bash e2e-maestro/scripts/run-matrix.sh --jobs 4
  bash e2e-maestro/scripts/run-matrix.sh --jobs 4 \
    --api-dir ../workshop_rest_api --front-dir ../flutter-workshop-front
  bash e2e-maestro/scripts/run-matrix.sh --session works-73 --jobs 3 base A F
  bash e2e-maestro/scripts/run-matrix.sh --dry-run --jobs 4
  bash e2e-maestro/scripts/run-matrix.sh --jobs 4 -- --ref feature/x base

Grupos, --ref, --front-ref, --keep-workers e --list passam intactos para o
run-suite.sh (tudo depois de `--` também). O w1 que este script subir é parado no
EXIT (web, proxy, api), salvo --keep-w1; um w1 que já estava no ar é reaproveitado e
nunca derrubado. Nunca toca no container do banco (db-up/db-down/db-recreate/
stack-down): banco inacessível = falha cedo pedindo db-up.sh.
USAGE
}

die() { # <mensagem> [exit code]
  echo "[matrix] ERRO: $1" >&2
  exit "${2:-2}"
}

abs_dir() { # <dir existente> -> caminho absoluto com symlinks resolvidos
  (cd "$1" && pwd -P)
}

API_ARG=""
FRONT_ARG=""
SESSION_ARG=""
WEB_MODE="profile"
JOBS=4
KEEP_W1=0
DRY_RUN=0
PASS_ARGS=()

while (( $# )); do
  case "$1" in
    --api-dir)
      [[ $# -ge 2 && -n "$2" ]] || die "--api-dir exige um diretório (worktree da API)."
      API_ARG="$2"; shift 2 ;;
    --front-dir)
      [[ $# -ge 2 && -n "$2" ]] || die "--front-dir exige um diretório (worktree do front)."
      FRONT_ARG="$2"; shift 2 ;;
    --front-dir=*) FRONT_ARG="${1#--front-dir=}"; shift ;;
    --session)
      [[ $# -ge 2 && -n "$2" ]] || die "--session exige um id (E2E_SESSION_ID)."
      SESSION_ARG="$2"; shift 2 ;;
    --session=*) SESSION_ARG="${1#--session=}"; shift ;;
    --api-dir=*) API_ARG="${1#--api-dir=}"; shift ;;
    --jobs)
      [[ $# -ge 2 && -n "$2" ]] || die "--jobs exige um valor (1..6)."
      JOBS="$2"; shift 2 ;;
    --jobs=*)
      JOBS="${1#--jobs=}"; shift ;;
    --web-mode)
      [[ $# -ge 2 && -n "$2" ]] || die "--web-mode exige um valor (profile|dev)."
      WEB_MODE="$2"; shift 2 ;;
    --web-mode=*)
      WEB_MODE="${1#--web-mode=}"; shift ;;
    --keep-w1) KEEP_W1=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; PASS_ARGS+=("$@"); break ;;
    *) PASS_ARGS+=("$1"); shift ;;
  esac
done

# --- Validação antes de subir qualquer processo (e antes de tocar no banco) ---------
if [[ -n "$API_ARG" ]]; then
  [[ -d "$API_ARG" ]] || die "--api-dir '$API_ARG' não existe; informe o worktree da API."
  API_ARG="$(abs_dir "$API_ARG")"
fi
if [[ -n "$FRONT_ARG" ]]; then
  [[ -d "$FRONT_ARG" ]] || die "--front-dir '$FRONT_ARG' não existe; informe o worktree do front."
  FRONT_ARG="$(abs_dir "$FRONT_ARG")"
fi
case "$WEB_MODE" in
  profile|dev) ;;
  *) die "--web-mode inválido ('$WEB_MODE'); use profile (default) ou dev." ;;
esac

# `--jobs` depois de `--` (ou misturado aos grupos) vence: o wrapper não duplica a flag
# e a decisão de ciclo de vida acompanha o valor que o run-suite.sh vai usar (last wins).
HAS_PASS_JOBS=0
for ((i = 0; i < ${#PASS_ARGS[@]}; i++)); do
  case "${PASS_ARGS[i]}" in
    --jobs|-j)
      if (( i + 1 < ${#PASS_ARGS[@]} )); then
        JOBS="${PASS_ARGS[i + 1]}"; HAS_PASS_JOBS=1
      fi ;;
    --jobs=*)
      JOBS="${PASS_ARGS[i]#--jobs=}"; HAS_PASS_JOBS=1 ;;
  esac
done
[[ "$JOBS" =~ ^[1-6]$ ]] || die "--jobs inválido: '$JOBS' (use 1..6)."

# --- Ambiente das worktrees/sessão: precisa valer ANTES do lib.sh (que o resolve) --
if [[ -n "$API_ARG" ]]; then
  export API_DIR="$API_ARG"
fi
if [[ -n "$FRONT_ARG" ]]; then
  export FRONT_DIR="$FRONT_ARG"
fi
if [[ -n "$SESSION_ARG" ]]; then
  export E2E_SESSION_ID="$SESSION_ARG"
fi
export E2E_WEB_MODE="$WEB_MODE"

[[ -f "$SCRIPTS_DIR/lib.sh" ]] \
  || die "lib.sh não encontrado em $SCRIPTS_DIR (E2E_MATRIX_SCRIPTS_DIR inválido?)."

# --- Args finais do run-suite.sh ---------------------------------------------------
CMD_ARGS=()
if (( HAS_PASS_JOBS == 0 )); then
  CMD_ARGS+=(--jobs "$JOBS")
fi
if (( DRY_RUN == 1 )); then
  CMD_ARGS+=(--dry-run)
fi
CMD_ARGS+=(${PASS_ARGS[@]+"${PASS_ARGS[@]}"})

# --dry-run: o run-suite.sh imprime o plano e sai sem tocar na stack (e sem workers).
# Sai antes do lib.sh: no modo portless o source reserva portas e reescreve o
# ports.env desta stack — um dry-run não pode mexer no w1 que já está no ar.
if (( DRY_RUN == 1 )); then
  echo "[matrix] --dry-run: repassando ao run-suite.sh (nada é subido nem derrubado)."
  exec bash "$SCRIPTS_DIR/run-suite.sh" ${CMD_ARGS[@]+"${CMD_ARGS[@]}"}
fi

# lib.sh: fonte única de RUNS_DIR/portas/saúde/banco (e do .env) desta stack.
# shellcheck source=scripts/lib.sh
source "$SCRIPTS_DIR/lib.sh"

# --- 1) Banco compartilhado: read-only, nunca sobe/derruba o container --------------
db_ready() {
  local out
  if ! out="$(e2e_psql -tAc 'SELECT 1;' 2>/dev/null)"; then
    return 1
  fi
  [[ "$(printf '%s' "$out" | tr -d '[:space:]')" == "1" ]]
}

if ! db_ready; then
  echo "[matrix] ERRO: PostgreSQL inacessível em ${E2E_DB_HOST}:${E2E_DB_PORT}/${E2E_DB_NAME}" >&2
  echo "[matrix] Suba o banco com: bash e2e-maestro/scripts/db-up.sh" >&2
  echo "[matrix] (este wrapper nunca sobe/derruba o container e2e-maestro-db: ele é compartilhado)." >&2
  exit 2
fi
echo "[matrix] banco OK em ${E2E_DB_HOST}:${E2E_DB_PORT}/${E2E_DB_NAME}"

# --- 2) Ciclo de vida do w1: só o que faltava, só o que este comando subiu ---------
STARTED_API=0
STARTED_PROXY=0
STARTED_WEB=0
CLEANED_UP=0

# Saúde do w1 (helpers do lib.sh). E2E_MATRIX_SKIP_HEALTH=1 trata tudo como fora do ar
# (testes offline sem curl/portless).
component_healthy() { # api|proxy|web
  if [[ "${E2E_MATRIX_SKIP_HEALTH:-0}" == "1" ]]; then
    return 1
  fi
  case "$1" in
    api) e2e_api_healthy ;;
    proxy) e2e_proxy_healthy ;;
    web) e2e_web_healthy ;;
    *) return 1 ;;
  esac
}

start_component() { # api|proxy|web
  local comp="$1"
  local script="$SCRIPTS_DIR/$comp-start.sh"
  if [[ ! -f "$script" ]]; then
    echo "[matrix] ERRO: $script não encontrado." >&2
    return 1
  fi
  echo "[matrix] w1: $comp fora do ar -> subindo ($(basename "$script"))"
  if ! bash "$script"; then
    echo "[matrix] ERRO: falha ao subir o $comp do w1 (log em $RUNS_DIR/$comp.log)." >&2
    return 1
  fi
  case "$comp" in
    api) STARTED_API=1 ;;
    proxy) STARTED_PROXY=1 ;;
    web) STARTED_WEB=1 ;;
  esac
}

# Idempotente (CLEANED_UP) e trigger no EXIT de todos os caminhos — inclusive falha do
# run-suite.sh e SIGINT/SIGTERM (trap 'exit N' cair no EXIT). Para na ordem inversa
# (web -> proxy -> api) SÓ os componentes que esta execução subiu; --keep-w1 não para
# nada e um w1 pré-existente nunca é tocado (as flags continuam 0).
# shellcheck disable=SC2329 # invocada pelos traps de EXIT/INT/TERM
cleanup() {
  trap - EXIT INT TERM
  if (( CLEANED_UP == 1 )); then
    return 0
  fi
  CLEANED_UP=1
  set +e
  local comp script
  if (( KEEP_W1 == 1 )); then
    echo "[matrix] --keep-w1: w1 fica no ar (pare depois com web-stop.sh/proxy-stop.sh/api-stop.sh)."
    return 0
  fi
  for comp in web proxy api; do
    case "$comp" in
      api) (( STARTED_API == 1 )) || continue ;;
      proxy) (( STARTED_PROXY == 1 )) || continue ;;
      web) (( STARTED_WEB == 1 )) || continue ;;
    esac
    script="$SCRIPTS_DIR/$comp-stop.sh"
    echo "[matrix] w1: parando $comp (subido por esta execução)"
    bash "$script" || echo "[matrix] AVISO: $(basename "$script") falhou (rc=$?) — confira $RUNS_DIR/$comp.pid." >&2
  done
  return 0
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for comp in api proxy web; do
  if component_healthy "$comp"; then
    echo "[matrix] w1: $comp já saudável (reaproveitado)"
    continue
  fi
  start_component "$comp"
done

export STARTED_API STARTED_PROXY STARTED_WEB

# --- 3) Suíte: exit code real do run-suite.sh (o cleanup roda no EXIT e o preserva) --
echo "[matrix] run-suite.sh ${CMD_ARGS[*]}"
RC=0
bash "$SCRIPTS_DIR/run-suite.sh" ${CMD_ARGS[@]+"${CMD_ARGS[@]}"} || RC=$?
exit "$RC"
