#!/usr/bin/env bash
set -euo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Variáveis de configuração *por execução*: o valor vindo do ambiente do chamador
# vence o `.env`. O `.env` é carregado com `set -a`, então sem isso ele sobrescreveria
# tudo e uma stack isolada (worker) não conseguiria trocar banco/portas/estado:
#   E2E_RUNS_DIR=.runs/w2 E2E_DB_NAME=workshop_db_w2 E2E_API_PORT=8095 \
#     bash e2e-maestro/scripts/api-start.sh
_E2E_OVERRIDE_VARS=(
  E2E_VIEWPORT
  E2E_RUNS_DIR
  E2E_DB_HOST E2E_DB_PORT E2E_DB_NAME E2E_DB_USER E2E_DB_PASSWORD
  E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT
  E2E_STORAGE_NAMESPACE
)
declare -A _CALLER_ENV=()
for _var in "${_E2E_OVERRIDE_VARS[@]}"; do
  if [[ -n "${!_var-}" ]]; then
    _CALLER_ENV["$_var"]="${!_var}"
  fi
done

if [[ -f "$E2E_ROOT/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$E2E_ROOT/.env"
  set +a
elif [[ -f "$E2E_ROOT/.env.example" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$E2E_ROOT/.env.example"
  set +a
fi

for _var in "${!_CALLER_ENV[@]}"; do
  # printf -v preserva o atributo de export (herdado do ambiente do chamador).
  printf -v "$_var" '%s' "${_CALLER_ENV[$_var]}"
done
unset _var _CALLER_ENV _E2E_OVERRIDE_VARS

# Diretório de estado por execução (pids, logs, trace do proxy, saída do Maestro).
# `E2E_RUNS_DIR` permite isolar workers (ex.: E2E_RUNS_DIR=.runs/w2); caminhos
# relativos são resolvidos a partir de $E2E_ROOT para não depender do CWD.
E2E_RUNS_DIR="${E2E_RUNS_DIR:-$E2E_ROOT/.runs}"
if [[ "$E2E_RUNS_DIR" != /* ]]; then
  E2E_RUNS_DIR="$E2E_ROOT/${E2E_RUNS_DIR#./}"
fi
RUNS_DIR="$E2E_RUNS_DIR"
mkdir -p "$RUNS_DIR"

E2E_DB_HOST="${E2E_DB_HOST:-127.0.0.1}"
E2E_DB_PORT="${E2E_DB_PORT:-5545}"
E2E_DB_NAME="${E2E_DB_NAME:-workshop_db}"
E2E_DB_USER="${E2E_DB_USER:-workshop_admin}"
E2E_DB_PASSWORD="${E2E_DB_PASSWORD:-pass}"
E2E_API_PORT="${E2E_API_PORT:-8085}"
E2E_PROXY_PORT="${E2E_PROXY_PORT:-8086}"
E2E_WEB_PORT="${E2E_WEB_PORT:-3000}"
# Namespace do storage local do Flutter Web (por worker: e2e_maestro_w2, ...).
E2E_STORAGE_NAMESPACE="${E2E_STORAGE_NAMESPACE:-e2e_maestro}"
E2E_VIEWPORT="${E2E_VIEWPORT:-1920x1400}"

e2e_psql() {
  PGPASSWORD="$E2E_DB_PASSWORD" psql \
    -h "$E2E_DB_HOST" \
    -p "$E2E_DB_PORT" \
    -U "$E2E_DB_USER" \
    -d "$E2E_DB_NAME" \
    -v ON_ERROR_STOP=1 \
    "$@"
}

port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tln "sport = :$port" | tail -n +2 | grep -q .
  else
    python3 -c "import socket, sys; s=socket.socket(); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1])))==0 else 1)" "$port"
  fi
}

stop_process_group() {
  local pid_file="$1"
  local label="$2"
  if [[ ! -f "$pid_file" ]]; then
    echo "[$label] nenhum PID encontrado ($pid_file)."
    return 0
  fi
  local pid
  pid="$(cat "$pid_file")"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      if ! kill -0 "$pid" 2>/dev/null; then
        break
      fi
      sleep 0.25
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    echo "[$label] encerrado (pgid/pid=$pid)."
  else
    echo "[$label] processo já não estava rodando (pid=$pid)."
  fi
  rm -f "$pid_file"
}

wait_port_free() {
  local port="$1"
  local label="$2"
  for _ in $(seq 1 20); do
    if ! port_in_use "$port"; then
      return 0
    fi
    sleep 0.25
  done
  if port_in_use "$port"; then
    echo "[$label] AVISO: porta $port ainda está ocupada." >&2
  fi
}

# --- Ref da API (api-start.sh --ref) ---------------------------------------------
# api-start.sh --ref grava "$RUNS_DIR/api.worktree" (linha 1: repo base, linha 2:
# worktree detached). Essa é a fonte da verdade sobre a ref em que a API desta stack
# roda; api-stop.sh apaga o arquivo junto com o worktree.

# Resolve <ref> no repo da API para um nome que `git worktree add --detach` aceita.
# Tenta a ref como veio e depois origin/<ref> (branch só remota). Imprime o nome
# resolvido; retorna 1 se nada resolver.
resolve_api_ref() {
  local ref="$1" repo="${2:-${API_DIR:-}}" cand
  [[ -n "$repo" && -d "$repo" ]] || return 1
  for cand in "$ref" "origin/$ref"; do
    if git -C "$repo" rev-parse --verify --quiet "${cand}^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

# SHA do commit de <ref> no repo da API (vazio se não resolver).
api_ref_sha() {
  local ref="$1" repo="${2:-${API_DIR:-}}"
  git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null || true
}

# Imprime "<sha> <worktree>" da API desta stack ($RUNS_DIR) quando ela subiu com
# --ref; não imprime nada quando subiu sem ref (checkout de API_DIR).
api_running_ref() {
  local f="$RUNS_DIR/api.worktree" wt sha
  [[ -f "$f" ]] || return 0
  wt="$(sed -n '2p' "$f")"
  [[ -n "$wt" && -d "$wt" ]] || return 0
  sha="$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)"
  [[ -n "$sha" ]] && printf '%s %s\n' "$sha" "$wt"
  return 0
}

# Confere se a API desta stack roda no commit <want_sha> (de <ref>). Retorna 1 com
# mensagem quando roda em outra ref ou sem ref. <label> identifica a stack (ex.: w2).
check_api_ref() {
  local label="$1" ref="$2" want_sha="$3" running sha wt
  running="$(api_running_ref)"
  if [[ -z "$running" ]]; then
    echo "[ref] ERRO $label: API no ar SEM --ref (checkout de ${API_DIR:-API_DIR}), mas foi pedido --ref '$ref' (${want_sha:0:12})." >&2
    return 1
  fi
  sha="${running%% *}"; wt="${running#* }"
  if [[ "$sha" != "$want_sha" ]]; then
    echo "[ref] ERRO $label: API no ar em ${sha:0:12} (worktree ${wt##*/}), mas foi pedido --ref '$ref' (${want_sha:0:12})." >&2
    return 1
  fi
  echo "[ref] $label: API já na ref '$ref' (${sha:0:12})."
}
