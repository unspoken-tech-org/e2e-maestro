#!/usr/bin/env bash
# Executa um grupo de flows em UMA única invocação do Maestro (otimização H3).
#
# Amortiza JVM + inicialização do browser entre os flows do grupo, mantendo:
#   - a mesma interface do runner por grupo (grupo, cenário, flows);
#   - o mesmo TSV de resultados ($RUNS_DIR/grupos-<grupo>.tsv, com RUNS_DIR vindo do lib.sh
#     — respeita E2E_RUNS_DIR para isolar workers);
#   - status e duração por flow (commands.json é a métrica canônica).
#
# Uso: bash e2e-maestro/scripts/run-flows.sh <grupo> <cenario.sh|none> <flow.yaml...>
# Ex.: bash e2e-maestro/scripts/run-flows.sh base none smoke_customers.yaml f24_new_order_from_delivered.yaml
set -uo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Estado/logs por execução vêm de lib.sh (respeita E2E_RUNS_DIR, inclusive do .env)
# sem ligar `set -e` aqui: este runner precisa continuar após um lote que falha
# para ainda gravar o TSV de resultados.
RUNS_DIR="$(bash -c 'source "$1" >/dev/null; printf "%s" "$RUNS_DIR"' _ "$E2E_ROOT/scripts/lib.sh")"
if [[ -z "$RUNS_DIR" ]]; then
  echo "[run-flows] ERRO: não foi possível resolver RUNS_DIR via $E2E_ROOT/scripts/lib.sh." >&2
  exit 1
fi

if [[ $# -lt 3 ]]; then
  echo "Uso: bash e2e-maestro/scripts/run-flows.sh <grupo> <cenario.sh|none> <flow.yaml...>" >&2
  exit 2
fi

GROUP=$1; shift
SCEN=$1; shift

RESULTS="$RUNS_DIR/grupos-${GROUP}.tsv"
: >"$RESULTS"

echo "### GRUPO $GROUP — cenário: $SCEN (batch)"

# Falhas fora dos flows também viram linha no TSV (status VERMELHO): o run-suite.sh
# as conta como NOVA mesmo quando outro lote do grupo tem só falhas KNOWN.
mark_fail() { printf '%s\tVERMELHO\t-\n' "$1" >>"$RESULTS"; }

bash "$E2E_ROOT/scripts/db-seed.sh" --reset || { echo "SEED_FAIL"; mark_fail SEED_FAIL; exit 90; }
if [[ "$SCEN" != "none" ]]; then
  SCEN_PATH="$SCEN"
  [[ -f "$SCEN_PATH" ]] || SCEN_PATH="$E2E_ROOT/db/scenarios/$SCEN"
  bash "$SCEN_PATH" || { echo "SCENARIO_FAIL $SCEN"; mark_fail SCENARIO_FAIL; exit 91; }
fi

FLOWS=()
NAMES=()
for flow in "$@"; do
  cand="$flow"
  [[ -f "$cand" ]] || cand="$E2E_ROOT/flows/$flow"
  [[ -f "$cand" ]] || cand="$E2E_ROOT/flows/$flow.yaml"
  if [[ ! -f "$cand" ]]; then
    echo "FLOW_NOT_FOUND $flow" >&2
    mark_fail FLOW_NOT_FOUND
    exit 93
  fi
  cand="$(cd "$(dirname "$cand")" && pwd)/$(basename "$cand")"
  FLOWS+=("$cand")
  NAMES+=("$(basename "${cand%.yaml}")")
done

TS=$(date +%Y%m%d-%H%M%S)
MAESTRO_OUT="$RUNS_DIR/maestro-out"
mkdir -p "$MAESTRO_OUT"
LOG="$RUNS_DIR/batch-${GROUP}-${TS}.log"
BEFORE=$(mktemp)
AFTER=$(mktemp)
find "$MAESTRO_OUT" -mindepth 1 -maxdepth 1 -type d -printf '%p\n' 2>/dev/null | sort >"$BEFORE"

start=$(date +%s%3N)
bash "$E2E_ROOT/scripts/run-flow.sh" "${FLOWS[@]}" >"$LOG" 2>&1
rc=$?
end=$(date +%s%3N)
wall=$(( (end - start) / 1000 ))

find "$MAESTRO_OUT" -mindepth 1 -maxdepth 1 -type d -printf '%p\n' 2>/dev/null | sort >"$AFTER"
RUN_DIR=$(comm -13 "$BEFORE" "$AFTER" | tail -1)
rm -f "$BEFORE" "$AFTER"
if [[ -z "$RUN_DIR" ]]; then
  RUN_DIR=$(ls -1dt "$MAESTRO_OUT"/*/ 2>/dev/null | head -1)
fi
RUN_DIR="${RUN_DIR%/}"

# Status vem do stdout do Maestro; duração canônica vem do commands.json de cada flow.
python3 - "$RUN_DIR" "$LOG" "$rc" "${NAMES[@]}" <<'PY' | tee -a "$RESULTS"
import glob
import json
import os
import re
import sys

outdir, log_path, maestro_rc = sys.argv[1], sys.argv[2], int(sys.argv[3])
names = sys.argv[4:]
# [Passed] flow (12s)  |  [Failed] flow (21s) (mensagem do erro)
status_re = re.compile(r'^\[(Passed|Failed)\]\s+(.+?)\s+\(([\d.]+s)\)')

log_status = {}
log_dur = {}
with open(log_path, encoding="utf-8", errors="replace") as fh:
    for line in fh:
        m = status_re.match(line.rstrip("\n"))
        if m:
            log_status[m.group(2)] = "VERDE" if m.group(1) == "Passed" else "VERMELHO"
            log_dur[m.group(2)] = m.group(3)

def commands_path(flow):
    candidates = glob.glob(os.path.join(outdir, "**", flow, "commands.json"), recursive=True)
    if not candidates:
        return None
    return max(candidates, key=os.path.getmtime)

def commands_ms(flow):
    path = commands_path(flow)
    if path is None:
        return None, None
    try:
        with open(path, encoding="utf-8") as fh:
            commands = json.load(fh)
    except (OSError, json.JSONDecodeError):
        return None, None
    failed = any((c.get("metadata") or {}).get("status") == "FAILED" for c in commands)
    # Span do primeiro ao último comando evita contar runFlow aninhado duas vezes.
    starts = [c["metadata"].get("timestamp") for c in commands]
    ends = [
        (c["metadata"].get("timestamp") or 0) + ((c["metadata"].get("duration") or 0))
        for c in commands
    ]
    if commands and all(isinstance(t, (int, float)) for t in starts):
        return max(ends) - min(starts), failed
    total = sum((c.get("metadata") or {}).get("duration") or 0 for c in commands)
    return total, failed

for name in names:
    total_ms, failed = commands_ms(name)
    status = log_status.get(name)
    if status is None and total_ms is not None:
        status = "VERDE" if maestro_rc == 0 else ("VERMELHO" if failed else "VERDE")
    if status is None:
        status = "SEM_RESULTADO"
    if total_ms is not None:
        dur = f"{round(total_ms / 1000)}s"
    else:
        dur = log_dur.get(name, "?")
    print(f"{name}\t{status}\t{dur}")
PY

fails=$(awk -F'\t' '$2 != "VERDE" {n++} END {print n+0}' "$RESULTS")
echo "### GRUPO $GROUP — wall flows: ${wall}s — maestro exit: ${rc} — falhas: $fails"
if [[ $rc -ne 0 && $fails -eq 0 ]]; then
  echo "### AVISO: Maestro retornou $rc sem flow marcado como falha; veja $LOG" >&2
  mark_fail MAESTRO_FAIL
  exit "$rc"
fi
exit "$fails"
