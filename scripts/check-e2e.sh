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
