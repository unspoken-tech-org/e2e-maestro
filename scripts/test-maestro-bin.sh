#!/usr/bin/env bash
# Testes leves da resolução do binário Maestro em scripts/run-flow.sh.
#
# Cobre o contrato do cache compartilhado do fork (WORKS-63):
#   - fork no cache XDG (${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork) vence;
#   - cópia legada em $E2E_ROOT/.runs/maestro-fork continua aceita (com aviso);
#   - sem fork e sem opt-out => FALHA com mensagem acionável (sem fallback silencioso);
#   - E2E_USE_STOCK_MAESTRO=1 => stock, com log explícito;
#   - MAESTRO_BIN do ambiente vence tudo (kind=env).
#
# Nada toca o fork real nem o Maestro instalado: HOME, XDG_CACHE_HOME, E2E_RUNS_DIR são
# temporários e os binários são scripts falsos que só imprimem um rótulo.
#
# Uso: bash e2e-maestro/scripts/test-maestro-bin.sh
set -uo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUN_FLOW="$E2E_ROOT/scripts/run-flow.sh"
LEGACY_FORK_DIR="$E2E_ROOT/.runs/maestro-fork"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/maestro-bin-test.XXXXXX")"
FAILED=0
LEGACY_CREATED=0

cleanup() {
  if [[ "$LEGACY_CREATED" == "1" ]]; then
    rm -rf "$LEGACY_FORK_DIR"
    rmdir "$E2E_ROOT/.runs" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

ok() { printf 'ok   - %s\n' "$1"; }
fail() {
  printf 'FAIL - %s\n' "$1"
  FAILED=1
}
skip() { printf 'skip - %s\n' "$1"; }

# fake_maestro <caminho> <rótulo>: binário falso que imprime rótulo + args e sai 0.
fake_maestro() {
  local path="$1" label="$2"
  mkdir -p "$(dirname "$path")"
  cat >"$path" <<EOF
#!/usr/bin/env bash
echo "FAKE-MAESTRO:$label \$*"
EOF
  chmod +x "$path"
}

# run_flow <nome> [VAR=valor...]: roda run-flow.sh isolado (HOME/XDG/RUNS em $TMP).
run_flow() {
  local name="$1"
  shift
  env -u MAESTRO_BIN -u E2E_USE_STOCK_MAESTRO -u E2E_FORK_DIR \
    HOME="$TMP/home-$name" \
    XDG_CACHE_HOME="$TMP/xdg-$name" \
    E2E_RUNS_DIR="$TMP/runs-$name" \
    "$@" \
    bash "$RUN_FLOW" "$TMP/flow.yaml" >"$TMP/$name.out" 2>"$TMP/$name.err"
  echo $? >"$TMP/$name.rc"
}

assert_rc() {
  local name="$1" want="$2" rc
  rc="$(cat "$TMP/$name.rc")"
  if [[ "$rc" == "$want" ]]; then
    ok "$name: exit $rc"
  else
    fail "$name: exit $rc (esperado $want)"
    sed 's/^/       /' "$TMP/$name.err" | tail -n 8
  fi
}

assert_out() {
  local name="$1" needle="$2" desc="$3"
  if grep -qF -- "$needle" "$TMP/$name.out"; then
    ok "$name: $desc"
  else
    fail "$name: $desc (stdout sem '$needle')"
    sed 's/^/       /' "$TMP/$name.out" | tail -n 5
  fi
}

assert_err() {
  local name="$1" needle="$2" desc="$3"
  if grep -qF -- "$needle" "$TMP/$name.err"; then
    ok "$name: $desc"
  else
    fail "$name: $desc (stderr sem '$needle')"
    sed 's/^/       /' "$TMP/$name.err" | tail -n 8
  fi
}

assert_no_out() {
  local name="$1" needle="$2" desc="$3"
  if grep -qF -- "$needle" "$TMP/$name.out"; then
    fail "$name: $desc (stdout executou o binário '$needle')"
  else
    ok "$name: $desc"
  fi
}

echo "1) fork no cache XDG (worktree sem .runs/ local)"
# O cache XDG de cada caso fica em $TMP/xdg-<nome> (ver run_flow).
XDG_FORK="$TMP/xdg-fork-cache/e2e-maestro/maestro-fork/bin/maestro"
fake_maestro "$XDG_FORK" "fork-cache"
run_flow fork-cache
assert_rc fork-cache 0
assert_out fork-cache "FAKE-MAESTRO:fork-cache" "executou o fork do cache XDG"
assert_err fork-cache "maestro=fork ($XDG_FORK)" "logou maestro=fork + caminho"

echo "2) cópia legada em .runs/maestro-fork (fallback de leitura)"
if [[ -e "$LEGACY_FORK_DIR" ]]; then
  skip "legacy: $LEGACY_FORK_DIR já existe neste checkout (não será tocado)"
else
  fake_maestro "$LEGACY_FORK_DIR/bin/maestro" "fork-legacy"
  LEGACY_CREATED=1
  run_flow legacy
  assert_rc legacy 0
  assert_out legacy "FAKE-MAESTRO:fork-legacy" "executou o fork legado"
  assert_err legacy "maestro=fork-legacy" "logou maestro=fork-legacy"
  assert_err legacy "maestro-fork.sh" "avisou como migrar para o cache"
  rm -rf "$LEGACY_FORK_DIR"
  rmdir "$E2E_ROOT/.runs" 2>/dev/null || true
  LEGACY_CREATED=0
fi

echo "3) sem fork e sem opt-out => falha explícita (sem fallback silencioso)"
fake_maestro "$TMP/home-missing/.maestro/bin/maestro" "stock"
run_flow missing
assert_rc missing 1
assert_err missing "maestro-fork.sh" "erro cita maestro-fork.sh"
assert_err missing "E2E_USE_STOCK_MAESTRO=1" "erro cita o opt-out explícito"
assert_no_out missing "FAKE-MAESTRO:stock" "não caiu no stock silenciosamente"

echo "4) sem fork mas com E2E_USE_STOCK_MAESTRO=1 => stock com log"
fake_maestro "$TMP/home-optout/.maestro/bin/maestro" "stock"
run_flow optout E2E_USE_STOCK_MAESTRO=1
assert_rc optout 0
assert_out optout "FAKE-MAESTRO:stock" "executou o stock"
assert_err optout "maestro=stock" "logou maestro=stock"
assert_err optout "E2E_USE_STOCK_MAESTRO=1" "avisou o opt-out"

echo "5) E2E_FORK_DIR explícito apontando para diretório inexistente => falha"
fake_maestro "$TMP/home-forkdir/.maestro/bin/maestro" "stock"
run_flow forkdir E2E_FORK_DIR="$TMP/nao-existe/maestro-fork"
assert_rc forkdir 1
assert_err forkdir "maestro-fork.sh" "erro cita maestro-fork.sh"
assert_no_out forkdir "FAKE-MAESTRO:stock" "não caiu no stock silenciosamente"

echo "6) MAESTRO_BIN do ambiente vence (kind=env)"
fake_maestro "$TMP/custom/maestro" "env-bin"
fake_maestro "$TMP/xdg-envbin/e2e-maestro/maestro-fork/bin/maestro" "fork-cache"
run_flow envbin MAESTRO_BIN="$TMP/custom/maestro"
assert_rc envbin 0
assert_out envbin "FAKE-MAESTRO:env-bin" "executou o binário do ambiente"
assert_err envbin "maestro=env ($TMP/custom/maestro)" "logou maestro=env + caminho"

echo "7) E2E_USE_STOCK_MAESTRO=1 sem stock instalado e sem MAESTRO_HOME => erro amigável (sem unbound variable)"
run_flow stock-missing E2E_USE_STOCK_MAESTRO=1
assert_rc stock-missing 1
assert_err stock-missing "maestro-fork.sh" "erro cita maestro-fork.sh"
if grep -qF "unbound variable" "$TMP/stock-missing.err"; then
  fail "stock-missing: abortou com unbound variable"
else
  ok "stock-missing: sem unbound variable"
fi

echo
if (( FAILED == 0 )); then
  echo "test-maestro-bin.sh PASSED"
  exit 0
fi
echo "test-maestro-bin.sh FAILED"
exit 1
