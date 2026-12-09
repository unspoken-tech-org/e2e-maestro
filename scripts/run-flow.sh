#!/usr/bin/env bash
# Executa flows Maestro em modo headless + --no-ansi (reduz stdout em ~99%)
# com viewport base configurável (E2E_VIEWPORT) e override on-the-fly (--viewport / --screen-size).
# Também isola a URL do Flutter Web por worker/sessão (E2E_WEB_URL / E2E_WEB_PORT; no modo
# portless, a rota https://w<k>-web.<sessão>.localhost dos workers-up.sh --env): os flows
# declaram http://localhost:3000, então fora do default eles rodam a partir de um espelho.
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

Maestro (ver [run-flow] no stderr):
  MAESTRO_BIN (env) > fork compartilhado em ${XDG_CACHE_HOME:-~/.cache}/e2e-maestro/maestro-fork
  (ou E2E_FORK_DIR) > cópia legada .runs/maestro-fork > stock ~/.maestro SÓ com opt-out.
  Sem fork e sem opt-out o script FALHA: compile com bash e2e-maestro/scripts/maestro-fork.sh
  ou use E2E_USE_STOCK_MAESTRO=1 para aceitar o Maestro stock (~2,5x mais lento).

URL do Flutter Web: E2E_WEB_URL (vence) > rota portless do worker/sessão
(https://w<k>-web.<sessão>.localhost) > http://localhost:${E2E_WEB_PORT} > http://localhost:3000.
Fora do default, os flows rodam espelhados em $E2E_RUNS_DIR/flows-mirror com a URL trocada.
E2E_API_URL/E2E_PROXY_URL resolvidos são exportados para o filho (e para o Maestro).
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

# ---------------------------------------------------------------------------
# URL/porta do Flutter Web por worker.
# Os ~80 YAML de flows/ (incl. subflows/, faults/, auth/) fixam
# `http://localhost:3000` no cabeçalho `url:` e em `openLink:`. Quando o alvo é
# outro (worker isolado), eles rodam a partir de um ESPELHO LEVE em
# $RUNS_DIR/flows-mirror com a URL trocada — 1 chamada python3 por execução em
# vez de 80 seds. No default (3000) nada é copiado e $E2E_ROOT/flows/ é usado
# direto, sem overhead.
DEFAULT_WEB_URL="http://localhost:3000"
TARGET_WEB_URL="${E2E_WEB_URL:-$(e2e_web_url)}"
TARGET_WEB_URL="${TARGET_WEB_URL%/}"  # `url:` do Maestro não aceita barra final
FLOWS_SRC_DIR="$E2E_ROOT/flows"
FLOWS_MIRROR_DIR=""

# URLs efetivas deste worker/sessão (portless: HTTPS .localhost). Exportadas para o
# Maestro e para cenários/subflows que precisem falar com a API/proxy sem assumir
# porta fixa (http://localhost:<porta> hardcoded).
E2E_API_URL="$(e2e_api_url)"
E2E_PROXY_URL="$(e2e_proxy_url)"
E2E_WEB_URL="$TARGET_WEB_URL"
export E2E_API_URL E2E_PROXY_URL E2E_WEB_URL
if [[ "$E2E_PORTLESS" == 1 ]]; then
  echo "[run-flow] sessão $E2E_SESSION (worker $E2E_WORKER): web=$E2E_WEB_URL proxy=$E2E_PROXY_URL api=$E2E_API_URL" >&2
fi

# Sincroniza só os .yaml e os .js do runScript (preservando subflows/, faults/, auth/,
# scripts/, config.yaml).
sync_flows_mirror() {
  local src="$FLOWS_SRC_DIR" dst="$FLOWS_MIRROR_DIR"
  mkdir -p "$dst"
  python3 - "$src" "$dst" "$DEFAULT_WEB_URL" "$TARGET_WEB_URL" <<'PY'
import os
import sys

src, dst, old, new = sys.argv[1:5]
for root, _dirs, files in os.walk(src):
    rel = os.path.relpath(root, src)
    out_dir = dst if rel == "." else os.path.join(dst, rel)
    sources = [name for name in files if name.endswith((".yaml", ".js"))]
    if not sources:
        continue
    os.makedirs(out_dir, exist_ok=True)
    for name in sources:
        with open(os.path.join(root, name), encoding="utf-8") as fh:
            content = fh.read()
        with open(os.path.join(out_dir, name), "w", encoding="utf-8") as fh:
            fh.write(content.replace(old, new))
PY
}

# Mapeia um argumento de flow (arquivo ou diretório, absoluto ou relativo) que
# esteja sob $E2E_ROOT/flows/ para o caminho equivalente no espelho. Qualquer
# outro argumento (flags extras do maestro, valores de `-e`) passa intacto.
map_flow_path() {
  local arg="$1" abs
  if [[ -z "$FLOWS_MIRROR_DIR" ]]; then
    printf '%s' "$arg"
    return 0
  fi
  case "$arg" in
    /*) abs="$arg" ;;
    *)  abs="$PWD/$arg" ;;
  esac
  if [[ -e "$abs" ]]; then
    abs="$(cd "$(dirname "$abs")" && pwd)/$(basename "$abs")"
  fi
  case "$abs" in
    "$FLOWS_SRC_DIR")   printf '%s' "$FLOWS_MIRROR_DIR" ;;
    "$FLOWS_SRC_DIR"/*) printf '%s' "$FLOWS_MIRROR_DIR/${abs#"$FLOWS_SRC_DIR"/}" ;;
    *)                  printf '%s' "$arg" ;;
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
# Binário do Maestro, em ordem de precedência:
#   1. MAESTRO_BIN do ambiente (ex.: cópia H0/h0 em scripts/maestro-h0.sh) — sempre respeitado.
#   2. Fork já compilado. O fork é CACHE COMPARTILHADO entre worktrees/workers e vive fora de
#      .runs/: ${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork (ou E2E_FORK_DIR).
#      O layout antigo ($E2E_ROOT/.runs/maestro-fork) continua aceito como fallback de LEITURA,
#      com aviso, para não invalidar builds já feitos.
#   3. Maestro stock em ~/.maestro — SÓ com opt-out explícito E2E_USE_STOCK_MAESTRO=1.
# Sem fork e sem opt-out o wrapper falha: cair no stock sem avisar custa ~2,5x o tempo da suíte.
MAESTRO_CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro"
FORK_MAESTRO="${E2E_FORK_DIR:-$MAESTRO_CACHE_ROOT/maestro-fork}/bin/maestro"
LEGACY_FORK_MAESTRO="$E2E_ROOT/.runs/maestro-fork/bin/maestro"
STOCK_MAESTRO="$HOME/.maestro/bin/maestro"

maestro_missing_error() {
  cat >&2 <<EOF
[run-flow] ERRO: maestro-fork não encontrado — recusando cair no Maestro stock, ~2,5x mais lento.
  procurado em: $FORK_MAESTRO
  legado:       $LEGACY_FORK_MAESTRO (aceito, se existir)
  Compile/atualize o fork (cache compartilhado, uma vez por máquina):
    bash e2e-maestro/scripts/maestro-fork.sh
  Opt-out explícito do fork (usa $STOCK_MAESTRO):
    E2E_USE_STOCK_MAESTRO=1 bash e2e-maestro/scripts/run-flow.sh <flow>
EOF
}

FORK_KIND=""
FORK_BIN=""
if [[ -n "${E2E_FORK_DIR:-}" ]]; then
  # Override explícito de diretório: não cai no .runs/ legado, que seria de outro cache.
  if [[ -x "$FORK_MAESTRO" ]]; then
    FORK_KIND="fork"
    FORK_BIN="$FORK_MAESTRO"
  fi
elif [[ -x "$FORK_MAESTRO" ]]; then
  FORK_KIND="fork"
  FORK_BIN="$FORK_MAESTRO"
elif [[ -x "$LEGACY_FORK_MAESTRO" ]]; then
  FORK_KIND="fork-legacy"
  FORK_BIN="$LEGACY_FORK_MAESTRO"
fi

if [[ -n "${MAESTRO_BIN:-}" ]]; then
  MAESTRO_KIND="env"
elif [[ "${E2E_USE_STOCK_MAESTRO:-0}" == "1" ]]; then
  MAESTRO_KIND="stock"
  MAESTRO_BIN="$STOCK_MAESTRO"
  echo "[run-flow] AVISO: E2E_USE_STOCK_MAESTRO=1 — usando Maestro stock (~2,5x mais lento que o fork)." >&2
elif [[ -n "$FORK_KIND" ]]; then
  MAESTRO_KIND="$FORK_KIND"
  MAESTRO_BIN="$FORK_BIN"
  if [[ "$MAESTRO_KIND" == "fork-legacy" ]]; then
    echo "[run-flow] AVISO: fork legado em .runs/ ($MAESTRO_BIN)." >&2
    echo "[run-flow]       Rode 'bash e2e-maestro/scripts/maestro-fork.sh' para migrá-lo para $MAESTRO_CACHE_ROOT/maestro-fork." >&2
  fi
else
  maestro_missing_error
  exit 1
fi

if [[ ! -x "$MAESTRO_BIN" ]]; then
  echo "[run-flow] ERRO: binário do Maestro ($MAESTRO_KIND) não encontrado/executável: $MAESTRO_BIN" >&2
  if [[ "$MAESTRO_KIND" == "stock" ]]; then
    echo "[run-flow] Instale o Maestro em ${MAESTRO_HOME:-$HOME/.maestro} ou compile o fork: bash e2e-maestro/scripts/maestro-fork.sh" >&2
  fi
  exit 1
fi
echo "[run-flow] maestro=$MAESTRO_KIND ($MAESTRO_BIN)" >&2

# Flutter Web fora da porta default: espelha os flows com a URL alvo e remapeia
# os argumentos de flow antes de entregá-los ao Maestro.
if [[ "$TARGET_WEB_URL" != "$DEFAULT_WEB_URL" ]]; then
  FLOWS_MIRROR_DIR="$RUNS_DIR/flows-mirror"
  sync_flows_mirror
  echo "[run-flow] web=$TARGET_WEB_URL -> flows espelhados em $FLOWS_MIRROR_DIR" >&2
  MAPPED_ARGS=()
  for _arg in "${MAESTRO_ARGS[@]}"; do
    MAPPED_ARGS+=("$(map_flow_path "$_arg")")
  done
  MAESTRO_ARGS=("${MAPPED_ARGS[@]}")
  unset _arg MAPPED_ARGS
fi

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
