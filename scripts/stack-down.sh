#!/usr/bin/env bash
# Derruba a stack E2E inteira (unidade systemd transitória -> watchdog -> workers
# w2..w3 -> Worker 1 -> WAHA mock/real -> Postgres), limpa processos/containers
# órfãos e remove as worktrees temporárias criadas por stack-up.sh, além de
# limpar .runs/stack.env, .runs/stack-unit.env, envfiles .runs/stack-unit.envfile*
# (inclusive nomes únicos de execuções interrompidas) e .runs/.stack-journal.*.
#
# Uso:
#   bash e2e-maestro/scripts/stack-down.sh
#   bash e2e-maestro/scripts/stack-down.sh -h
#
# É seguro rodar sem stack ativa: serviços ausentes e worktrees já removidas
# apenas geram mensagens informativas.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/stack-unit.sh
source "$(dirname "$0")/stack-unit.sh"

SCRIPTS="$E2E_ROOT/scripts"
RUNS_ROOT="$E2E_ROOT/.runs"
STACK_STATE="$RUNS_ROOT/stack.env"
WORKTREES_DIR="$RUNS_ROOT/worktrees"

export E2E_RUNS_DIR="$RUNS_ROOT"

usage() {
  sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

case "${1:-}" in
  "") ;;
  -h|--help) usage ;;
  *) usage ;;
esac

# Metadados da stack ativa (se existirem): API_BASE_DIR/FRONT_BASE_DIR guardam os
# checkouts principais e API_WORKTREE/FRONT_WORKTREE os caminhos a remover.
if [[ -f "$STACK_STATE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$STACK_STATE"
  set +a
  echo "[stack-down] metadados carregados de ${STACK_STATE#"$E2E_ROOT"/}."
else
  echo "[stack-down] sem $STACK_STATE; usando caminhos padrão (API_DIR/FRONT_DIR do .env)."
fi

# Marcador da unidade gravado antes do systemd-run: cobre falhas em que o
# stack-up não chegou a escrever .runs/stack.env.
if [[ -f "$STACK_UNIT_MARKER" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$STACK_UNIT_MARKER"
  set +a
fi
STACK_SYSTEMD_UNIT="${STACK_SYSTEMD_UNIT:-}"

API_BASE_DIR="${API_BASE_DIR:-$API_DIR}"
FRONT_BASE_DIR="${FRONT_BASE_DIR:-$FRONT_DIR}"
API_WORKTREE="${API_WORKTREE:-$WORKTREES_DIR/api}"
FRONT_WORKTREE="${FRONT_WORKTREE:-$WORKTREES_DIR/front}"

# Remove só worktrees sob .runs/worktrees (nunca o checkout principal).
remove_temp_worktree() {
  local label="$1" base="$2" wt="$3" resolved_wt resolved_root
  if [[ -z "$base" || -z "$wt" ]]; then
    echo "[stack-down] AVISO: $label sem base/worktree configurada; pulando." >&2
    return 0
  fi
  resolved_wt="$(realpath -m "$wt")"
  resolved_root="$(realpath -m "$WORKTREES_DIR")"
  if [[ "$resolved_wt" != "$resolved_root"/* ]]; then
    echo "[stack-down] AVISO: $label worktree fora de $WORKTREES_DIR ($wt); não removendo." >&2
    return 1
  fi
  if [[ ! -d "$base" ]]; then
    echo "[stack-down] $label: repositório base ausente ($base); pulando worktree." >&2
    return 1
  fi

  if git -C "$base" worktree list --porcelain 2>/dev/null | grep -Fxq "worktree $resolved_wt"; then
    if git -C "$base" worktree remove --force "$resolved_wt" 2>/dev/null; then
      echo "[stack-down] $label: worktree removida ($resolved_wt)."
    else
      rm -rf "$resolved_wt"
      echo "[stack-down] $label: worktree removida à força ($resolved_wt)."
    fi
  elif [[ -d "$resolved_wt" ]]; then
    rm -rf "$resolved_wt"
    echo "[stack-down] $label: diretório de worktree órfão removido ($resolved_wt)."
  else
    echo "[stack-down] $label: worktree já ausente ($resolved_wt)."
  fi
  git -C "$base" worktree prune >/dev/null 2>&1 || true
}

# O watchdog (stack-up.sh --watch) sai primeiro: senão ressuscita o que for parado.
echo "[stack-down] parando watchdog, se ativo (stack-watch.sh stop)..."
bash "$SCRIPTS/stack-watch.sh" stop || true

# A unidade transitória agrupa API/proxy/web/Fake WAHA/watchdog no cgroup dela:
# parar a unidade encerra o que restar e reset-failed limpa o estado "failed".
if [[ -n "$STACK_SYSTEMD_UNIT" ]]; then
  if stack_systemd_available; then
    if stack_unit_known "$STACK_SYSTEMD_UNIT"; then
      echo "[stack-down] parando unidade systemd $STACK_SYSTEMD_UNIT (systemctl --user stop)..."
      systemctl --user stop "$STACK_SYSTEMD_UNIT" >/dev/null 2>&1 || true
      systemctl --user reset-failed "$STACK_SYSTEMD_UNIT" >/dev/null 2>&1 || true
      if stack_unit_known "$STACK_SYSTEMD_UNIT"; then
        echo "[stack-down] AVISO: unidade $STACK_SYSTEMD_UNIT ainda registrada após stop/reset-failed." >&2
      else
        echo "[stack-down] unidade $STACK_SYSTEMD_UNIT parada e limpa."
      fi
    else
      echo "[stack-down] unidade $STACK_SYSTEMD_UNIT já não existe; nada a parar."
      systemctl --user reset-failed "$STACK_SYSTEMD_UNIT" >/dev/null 2>&1 || true
    fi
  else
    echo "[stack-down] systemd de usuário indisponível; ignorando unidade $STACK_SYSTEMD_UNIT."
  fi
fi

echo "[stack-down] derrubando workers e serviços (workers-down.sh --all)..."
workers_rc=0
bash "$SCRIPTS/workers-down.sh" --all || workers_rc=$?
if (( workers_rc != 0 )); then
  echo "[stack-down] workers-down.sh retornou $workers_rc; a limpeza de órfãos abaixo deve resolver as portas." >&2
fi

echo "[stack-down] parando Fake WAHA, se ativo (waha-mock-stop.sh)..."
bash "$SCRIPTS/waha-mock-stop.sh" || true

echo "[stack-down] parando WAHA real, se ativo (waha-real-stop.sh)..."
bash "$SCRIPTS/waha-real-stop.sh" || true

echo "[stack-down] limpando processos/containers órfãos (stack-procs.sh kill --all)..."
procs_rc=0
bash "$SCRIPTS/stack-procs.sh" kill --all || procs_rc=$?

echo "[stack-down] removendo worktrees temporárias..."
wt_rc=0
remove_temp_worktree "API" "$API_BASE_DIR" "$API_WORKTREE" || wt_rc=1
remove_temp_worktree "front" "$FRONT_BASE_DIR" "$FRONT_WORKTREE" || wt_rc=1

if [[ -f "$STACK_STATE" ]]; then
  rm -f "$STACK_STATE"
  echo "[stack-down] ${STACK_STATE#"$E2E_ROOT"/} removido."
else
  echo "[stack-down] ${STACK_STATE#"$E2E_ROOT"/} já não existia."
fi
if [[ -f "$STACK_UNIT_MARKER" ]]; then
  rm -f "$STACK_UNIT_MARKER"
  echo "[stack-down] ${STACK_UNIT_MARKER#"$E2E_ROOT"/} removido."
fi
# Envfiles têm nome único por execução (e podem sobrar de uma execução
# interrompida ou de versões antigas do systemd, sem Type=exec).
for envfile in "$RUNS_ROOT"/stack-unit.envfile*; do
  [[ -e "$envfile" ]] || continue
  rm -f "$envfile"
  echo "[stack-down] ${envfile#"$E2E_ROOT"/} removido."
done
if [[ -f "$STACK_UNIT_ENV_FILE" ]]; then
  rm -f "$STACK_UNIT_ENV_FILE"
  echo "[stack-down] ${STACK_UNIT_ENV_FILE#"$E2E_ROOT"/} removido."
fi
# Diretórios do follow do journal (FIFO + cursor) de execuções interrompidas.
for journal_dir in "$RUNS_ROOT"/.stack-journal.*; do
  [[ -d "$journal_dir" ]] || continue
  rm -rf "$journal_dir"
  echo "[stack-down] ${journal_dir#"$E2E_ROOT"/} removido."
done
rmdir "$WORKTREES_DIR" 2>/dev/null || true

if (( procs_rc != 0 || wt_rc != 0 )); then
  echo "[stack-down] AVISO: stack derrubada com pendências (procs=$procs_rc, worktrees=$wt_rc)." >&2
  echo "[stack-down]        Confira com: bash $SCRIPTS/stack-procs.sh list" >&2
  exit 1
fi
echo "[stack-down] stack E2E derrubada."
