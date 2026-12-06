#!/usr/bin/env bash
set -euo pipefail

# Static guardrails for e2e-maestro scripts, scenarios, and flows.
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0

echo "1) Checking shell syntax (bash -n)..."
while IFS= read -r -d '' sh_file; do
  if ! bash -n "$sh_file"; then
    echo "FAIL: syntax error in $sh_file"
    fail=1
  fi
done < <(find "$E2E_ROOT/scripts" -maxdepth 3 -name "*.sh" -print0)

echo "2) Checking scenario scripts do not hardcode API port 8085..."
if [[ -d "$E2E_ROOT/scripts/scenarios" ]]; then
  if grep -rnE '127\.0\.0\.1:8085|localhost:8085' "$E2E_ROOT/scripts/scenarios/"; then
    echo "FAIL: scenario scripts must use \${E2E_API_PORT}, not hardcoded 8085"
    fail=1
  fi
fi

echo "3) Checking .env, .runs/, and .evidence/ are not tracked in git..."
if git -C "$E2E_ROOT" ls-files --error-unmatch .env >/dev/null 2>&1; then
  echo "FAIL: .env is tracked in git"
  fail=1
fi
if [[ -n "$(git -C "$E2E_ROOT" ls-files .runs)" ]]; then
  echo "FAIL: .runs/ files are tracked in git"
  fail=1
fi
if [[ -n "$(git -C "$E2E_ROOT" ls-files .evidence)" ]]; then
  echo "FAIL: .evidence/ files are tracked in git"
  fail=1
fi

echo "4) Checking YAML flows..."
python3 - "$E2E_ROOT/flows" <<'PY' || fail=1
import glob, os, sys

flows_dir = sys.argv[1]
files = sorted(glob.glob(os.path.join(flows_dir, "**", "*.yaml"), recursive=True))
if not files:
    print("FAIL: no YAML flows found")
    sys.exit(1)

try:
    import yaml  # type: ignore
except ImportError:
    # Fallback: ensure files are non-empty and valid UTF-8
    for f in files:
        text = open(f, encoding="utf-8").read().strip()
        if not text:
            print(f"FAIL: empty flow {f}")
            sys.exit(1)
    print(f"OK: {len(files)} flow files checked (UTF-8/non-empty; PyYAML not installed)")
    sys.exit(0)

errors = 0
for f in files:
    try:
        list(yaml.safe_load_all(open(f, encoding="utf-8")))
    except Exception as exc:
        print(f"FAIL: invalid YAML in {f}: {exc}")
        errors += 1

if errors:
    sys.exit(1)
print(f"OK: {len(files)} YAML flows valid")
PY

echo "4b) Checking flows/known-failures.tsv (header, WORKS-id, expira, flow existente)..."
# Branch atual (E2E_CHECK_BRANCH > GITHUB_HEAD_REF > git): entrada cuja WORKS-id é a WI
# da branch (*WORKS-<n>*) gera WARN, não falha — a quarentena é da própria tarefa.
CHECK_BRANCH="${E2E_CHECK_BRANCH:-${GITHUB_HEAD_REF:-$(git -C "$E2E_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || true)}}"
python3 - "$E2E_ROOT/flows" "$CHECK_BRANCH" <<'PY' || fail=1
import datetime, os, re, sys

flows_dir = sys.argv[1]
branch = sys.argv[2] if len(sys.argv) > 2 else ""
m = re.search(r"WORKS-(\d+)", branch, re.IGNORECASE)
branch_wi = f"WORKS-{m.group(1)}" if m else None
path = os.path.join(flows_dir, "known-failures.tsv")
if not os.path.exists(path):
    print("FAIL: flows/known-failures.tsv ausente (mantenha ao menos o cabeçalho)")
    sys.exit(1)
header = ["flow", "motivo", "WORKS-id", "expira"]
today = datetime.date.today()
errors = 0
with open(path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()
if not lines or lines[0].split("\t") != header:
    print("FAIL: known-failures.tsv: cabeçalho deve ser " + "\\t".join(header))
    sys.exit(1)
for n, line in enumerate(lines[1:], start=2):
    if not line.strip() or line.startswith("#"):
        continue
    cols = line.split("\t")
    if len(cols) != 4:
        print(f"FAIL: known-failures.tsv:{n}: esperadas 4 colunas separadas por TAB, achei {len(cols)}")
        errors += 1
        continue
    flow, motivo, works, expira = (c.strip() for c in cols)
    name = flow if flow.endswith(".yaml") else flow + ".yaml"
    if not os.path.isfile(os.path.join(flows_dir, name)):
        print(f"FAIL: known-failures.tsv:{n}: flow inexistente '{flow}' (caminho relativo a flows/)")
        errors += 1
    if not motivo:
        print(f"FAIL: known-failures.tsv:{n}: motivo vazio")
        errors += 1
    if not re.fullmatch(r"WORKS-\d+", works):
        print(f"FAIL: known-failures.tsv:{n}: WORKS-id ausente/inválido '{works}' (ex.: WORKS-58)")
        errors += 1
    elif branch_wi and works.upper() == branch_wi:
        print(f"WARN: known-failures.tsv:{n}: '{flow}' está em quarentena pela WI da branch atual ({branch_wi}, branch '{branch}'): corrija o flow nesta tarefa antes do merge")
    try:
        exp = datetime.date.fromisoformat(expira)
    except ValueError:
        print(f"FAIL: known-failures.tsv:{n}: expira inválida '{expira}' (YYYY-MM-DD)")
        errors += 1
        continue
    if exp < today:
        print(f"FAIL: known-failures.tsv:{n}: entrada vencida em {expira} ('{flow}'): corrija o flow ou renove com motivo")
        errors += 1
if errors:
    sys.exit(1)
print(f"OK: known-failures.tsv ({len([l for l in lines[1:] if l.strip() and not l.startswith('#')])} entrada(s))")
PY

echo "4c) Testing run-suite.sh classify_group (KNOWN x NOVA, seed/cenário, smoke)..."
CLASSIFY_OUT="$(mktemp)"
trap 'rm -f "$CLASSIFY_OUT"' EXIT
bash "$E2E_ROOT/scripts/test-classify.sh" >"$CLASSIFY_OUT" 2>&1 || { cat "$CLASSIFY_OUT"; fail=1; }
tail -1 "$CLASSIFY_OUT"; rm -f "$CLASSIFY_OUT"

if (( fail != 0 )); then
  echo "check-e2e.sh FAILED"
  exit 1
fi

echo "5) Checking flows do not use fragile coordinate taps (point:)..."
if grep -rnE '^\s+point:' "$E2E_ROOT/flows/"; then
  echo "FAIL: flows must use Semantics(identifier:), not fragile coordinate taps (point:)"
  exit 1
fi
echo "check-e2e.sh PASSED"
