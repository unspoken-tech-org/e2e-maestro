#!/usr/bin/env bash
# Executa flows Maestro em modo headless + --no-ansi (reduz stdout em ~99%)
# com viewport base configurável (E2E_VIEWPORT) e override on-the-fly (--viewport / --screen-size).
set -euo pipefail
source "$(dirname "$0")/lib.sh"

usage() {
  cat >&2 <<'EOF'
Uso: bash e2e-maestro/scripts/run-flow.sh [opções] <flow.yaml|dir> [flags extras do maestro]

Opções do wrapper:
  --viewport <WxH|preset>     Define o viewport headless desta execução (sobrescreve E2E_VIEWPORT).
                              Presets: tall (1920x1400), fhd (1920x1080), desktop (1440x900), tablet (768x1024), mobile (390x844).
  --screen-size <WxH|preset>  Alias compatível com o flag nativo do Maestro.
  --headed                    Executa com janela visível (sem --headless).
  -h, --help                  Mostra esta ajuda.

Precedência do viewport: --viewport/--screen-size > E2E_VIEWPORT (env) > .env > 1920x1400.
EOF
}

resolve_viewport() {
  case "$1" in
    tall)    echo "1920x1400" ;;
    fhd)     echo "1920x1080" ;;
    desktop) echo "1440x900" ;;
    tablet)  echo "768x1024" ;;
    mobile)  echo "390x844" ;;
    *)       echo "$1" ;;
  esac
}

if [[ $# -eq 0 ]]; then
  usage
  exit 2
fi

VIEWPORT="$E2E_VIEWPORT"
HEADED=0
MAESTRO_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --viewport|--screen-size)
      if [[ $# -lt 2 ]]; then
        echo "[run-flow] ERRO: $1 exige um valor (ex.: 1440x900, mobile, tablet, fhd)." >&2
        exit 2
      fi
      VIEWPORT="$2"
      shift 2
      ;;
    --viewport=*|--screen-size=*)
      VIEWPORT="${1#*=}"
      shift
      ;;
    --headed)
      HEADED=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      MAESTRO_ARGS+=("$1")
      shift
      ;;
  esac
done

if [[ ${#MAESTRO_ARGS[@]} -eq 0 ]]; then
  usage
  exit 2
fi

VIEWPORT="$(resolve_viewport "$VIEWPORT")"
if [[ ! "$VIEWPORT" =~ ^[1-9][0-9]*x[1-9][0-9]*$ ]]; then
  echo "[run-flow] ERRO: viewport inválido '$VIEWPORT'. Use {Width}x{Height} (ex.: 1440x900) ou preset (desktop, fhd, tablet, mobile)." >&2
  exit 2
fi

export PATH="$HOME/.maestro/bin:$PATH"
# H0 opt-in: MAESTRO_BIN aponta para uma cópia patchada (scripts/maestro-h0.sh).
MAESTRO_BIN="${MAESTRO_BIN:-$HOME/.maestro/bin/maestro}"
MAESTRO_OUT="$RUNS_DIR/maestro-out"
mkdir -p "$MAESTRO_OUT"
date -u +"%Y-%m-%dT%H:%M:%SZ" > "$RUNS_DIR/last-run.ts"

CMD=("$MAESTRO_BIN" test --no-ansi --test-output-dir "$MAESTRO_OUT")
if [[ $HEADED -eq 0 ]]; then
  CMD+=(--headless --screen-size "$VIEWPORT")
fi
# Massa por cenário (db/scenarios/*.sh) grava ids em .runs/scenario-*.env; viram `-e` do Maestro.
for env_file in "$RUNS_DIR"/scenario-*.env; do
  [[ -f $env_file ]] || continue
  while IFS= read -r line; do
    [[ $line =~ ^[A-Z_][A-Z0-9_]*= ]] && CMD+=(-e "$line")
  done <"$env_file"
done
CMD+=("${MAESTRO_ARGS[@]}")

set +e
"${CMD[@]}"
rc=$?
set -e

if [[ $rc -ne 0 ]]; then
  echo "[run-flow] FALHOU (exit=$rc, viewport=$VIEWPORT). Para triagem enxuta rode: bash e2e-maestro/scripts/triage.sh" >&2
fi
exit $rc
