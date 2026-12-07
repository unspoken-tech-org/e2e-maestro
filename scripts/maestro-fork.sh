#!/usr/bin/env bash
# Fork do Maestro 2.13.0 para o driver Web: injeta o maestro-web.js uma vez por página, torna o
# sleep de JS configurável e troca digitação/apagamento caractere-a-caractere por chamadas em bloco.
#
# O driver original reavalia os 15.7 KB do maestro-web.js antes de CADA executeJS e dorme
# 100 ms fixos. A cópia H0 (scripts/maestro-h0.sh) só reduziu o sleep para 50 ms por patch
# de constante. Este fork vai além, compilando o maestro-client a partir do fonte v2.13.0
# com patches pequenos e revisáveis (scripts/maestro-fork/*.patch), aplicados na ordem
# alfabética do nome do arquivo:
#
#   1. O script é injetado uma vez por página. O teste de presença viaja na MESMA avaliação
#      da expressão (`typeof window.maestro`), então não custa round-trip extra e não pode
#      divergir da página que executa o comando: navegação/reload/launchApp/clearState
#      derrubam o window.maestro, o probe responde "faltando" e o script é reinjetado.
#   2. Sleep configurável por system property:
#        -Dmaestro.web.js.sleep.ms         (default do shim 0) — antes de cada leitura
#        -Dmaestro.web.js.inject.sleep.ms  (default 50) — logo após (re)injetar
#      Histórico: na primeira medição 0 ms quebrava f24_new_order_from_customer_detail (4/4
#      vermelho), por isso o default compilado no jar continua 50. Depois do T1.2 (dados e
#      seletores estabilizados) 0 ms ficou 5/5 verde nos flows críticos, e o shim passou a
#      gravar 0. Volte para 50 com MAESTRO_WEB_JS_SLEEP_MS=50 se um tap cair em linha velha.
#      O launcher do fork traduz MAESTRO_WEB_JS_SLEEP_MS / MAESTRO_WEB_JS_INJECT_SLEEP_MS para
#      essas properties, e respeita MAESTRO_OPTS do chamador.
#   3. eraseText: sleep final 1000 -> 100 ms (mesmo ajuste já validado na H0).
#
# Os itens 4 e 5 vêm do patch 02-fast-input-erase.patch:
#
#   4. inputText em bloco: o texto inteiro vai em UM sendKeys, sem loop char-a-char nem o
#      sleep aleatório de 20-100 ms por caractere. Configurável por system property:
#        -Dmaestro.web.input.mode       (default "bulk"; "char" restaura o loop antigo)
#        -Dmaestro.web.input.delay.ms   (default 0; no modo "char", 0 = random 20-100 ms)
#   5. eraseText com Ctrl+A: a partir de 10 caracteres, Ctrl+A + Backspace numa só chamada,
#      pelo mesmo element.sendKeys que o backspace usa (funciona no <input> escondido do
#      Flutter Web). Abaixo disso continuam os backspaces, com delay configurável.
#        -Dmaestro.web.erase.selectall  (default "true")
#
# Os itens 6 a 8 vêm do patch 03-fast-tap-settle-cache.patch:
#
#   6. tap: o pointer move antes do clique (400 ms no upstream) vira property:
#        -Dmaestro.web.pointer.move.ms  (default 300; 0 = movimento instantâneo)
#   7. waitForAppToSettle: o upstream descarta o timeoutMs do comando e lê a hierarquia 10x com
#      200 ms entre leituras. O fork respeita o timeoutMs (ou o orçamento implícito de 2 s do
#      upstream quando não vem nenhum) e faz polling a cada:
#        -Dmaestro.web.settle.poll.ms   (default 50; 0 = leituras seguidas)
#      A pausa fica em ScreenshotUtils (mesmo :maestro-client) como parâmetro opcional; os
#      drivers Android/iOS não passam o parâmetro e mantêm o comportamento upstream.
#   8. Caches CDP: um único ObjectMapper; o target CDP de executeJS (evita /json + windowHandle
#      por leitura) e o window.innerHeight do scrollToPoint. Ambos caem em launchApp, openLink,
#      troca de janela (detectWindowChange), close e em qualquer erro de avaliação — que então
#      tenta de novo uma vez contra um target recém-listado.
#
# O item 9 vem do patch 04-selective-pointer-move.patch:
#
#   9. pointerMove SELETIVO: o move antes do clique só existe para dar tempo ao foco de texto
#      no Flutter Web (medido: um move de 50 ms ainda quebra o foco do <input> de busca em
#      smoke_customers, f24_orders_search_ap_os e f25_customer_cnpj). Clique em card/chip/item
#      de drawer não precisa dele, e é a maior parte da suíte. No modo seletivo (default) o
#      driver pergunta UMA vez por tap ao DOM (activeElement + elementFromPoint no alvo):
#        - alvo/activeElement editável  => delay de foco (default 300 ms)
#        - qualquer outro alvo          => 0 ms (move instantâneo)
#        -Dmaestro.web.pointer.move.mode     (default "selective"; "fixed" = delay em todo tap)
#        -Dmaestro.web.pointer.move.input.ms (default = pointer.move.ms, 300 no shim)
#      Volte para o comportamento antigo com MAESTRO_WEB_POINTER_MOVE_MODE=fixed se algum flow
#      revelar flake de foco.
#
# Intocado de propósito (load-bearing): scrollToPoint de 3000 ms, waitUntilScreenIsStatic.
#
# A cópia fica no cache compartilhado entre worktrees, FORA de .runs/ (que é por
# execução/por worktree): ${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork (bin
# com um shim + lib com symlinks e só o maestro-client.jar do fork). Nada em ~/.maestro é
# alterado. O fonte é clonado em .../e2e-maestro/maestro-src e o JDK 17 do build fica em
# .../e2e-maestro/toolchains (ambos cacheados, um único build serve todos os worktrees).
# Cópias antigas em $E2E_ROOT/.runs/ (maestro-fork, maestro-src, toolchains) são migradas
# para o cache na primeira execução.
#
# Uso:
#   bash e2e-maestro/scripts/maestro-fork.sh                  # compila/atualiza a cópia
#   bash e2e-maestro/scripts/maestro-fork.sh --status          # mostra o estado
#   bash e2e-maestro/scripts/maestro-fork.sh --force           # recompila do zero
#   bash e2e-maestro/scripts/maestro-fork.sh --clean           # remove a cópia do fork
#   bash e2e-maestro/scripts/maestro-fork.sh --clean --all     # remove cópia + fonte + JDK
#
# Depois use (run-flow.sh/run-suite.sh acham o fork sozinhos, sem env var):
#   bash e2e-maestro/scripts/run-flow.sh <flow.yaml>
#   # override explícito do binário:
#   MAESTRO_BIN="${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork/bin/maestro" \
#     bash e2e-maestro/scripts/run-flows.sh <grupo> <cenario|none> <flows...>
#
# Variáveis: MAESTRO_HOME (default ~/.maestro),
#            E2E_FORK_DIR (default ${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork),
#            MAESTRO_FORK_SRC (default .../e2e-maestro/maestro-src),
#            MAESTRO_FORK_JDK17 (JDK 17 para o build; senão detecta/baixa),
#            MAESTRO_WEB_JS_SLEEP_MS (default 0; 50 = valor conservador anterior),
#            MAESTRO_WEB_JS_INJECT_SLEEP_MS (default 50),
#            MAESTRO_WEB_INPUT_MODE (default bulk; "char" = loop antigo),
#            MAESTRO_WEB_INPUT_DELAY_MS (default 0; só no modo "char"),
#            MAESTRO_WEB_ERASE_SELECTALL (default true; false = só backspaces),
#            MAESTRO_WEB_POINTER_MOVE_MS (default 300; upstream 400),
#            MAESTRO_WEB_POINTER_MOVE_MODE (default selective; fixed = delay em todo tap),
#            MAESTRO_WEB_POINTER_MOVE_INPUT_MS (default = MAESTRO_WEB_POINTER_MOVE_MS),
#            MAESTRO_WEB_SETTLE_POLL_MS (default 50; upstream 200).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MAESTRO_HOME="${MAESTRO_HOME:-$HOME/.maestro}"
# Cache compartilhado entre worktrees: um único build serve todos os checkouts. `.runs/` é
# por execução/por worktree, então a cópia do fork e os insumos do build ficam fora dele.
CACHE_ROOT="${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro"
OUT="${E2E_FORK_DIR:-$CACHE_ROOT/maestro-fork}"
SRC_DIR="${MAESTRO_FORK_SRC:-$CACHE_ROOT/maestro-src}"
TOOLCHAIN_DIR="$CACHE_ROOT/toolchains"
JDK_CACHE="$TOOLCHAIN_DIR/jdk-17"
BUILD_LOG="$CACHE_ROOT/maestro-fork-build.log"
# Layout antigo (dentro de $E2E_ROOT/.runs): continua aceito por run-flow.sh como fallback
# de leitura e é migrado para o cache aqui, na primeira execução.
LEGACY_OUT="$E2E_ROOT/.runs/maestro-fork"
LEGACY_SRC="$E2E_ROOT/.runs/maestro-src"
LEGACY_TOOLCHAIN_DIR="$E2E_ROOT/.runs/toolchains"
PATCH_DIR="$SCRIPT_DIR/maestro-fork"
# Patches aplicados nesta ordem. Ao adicionar um novo *.patch, basta incluí-lo aqui (depois do
# anterior): ensure_source reverte na ordem inversa e aplica na ordem declarada.
PATCHES=(
  "$PATCH_DIR/maestro-2.13.0-inject-web-script-once.patch"
  "$PATCH_DIR/02-fast-input-erase.patch"
  "$PATCH_DIR/03-fast-tap-settle-cache.patch"
  "$PATCH_DIR/04-selective-pointer-move.patch"
)
SRC_JAR="$MAESTRO_HOME/lib/maestro-client.jar"
EXPECTED_VERSION="2.13.0"
MAESTRO_REPO="https://github.com/mobile-dev-inc/maestro"
MARKER="__maestroWebScriptMissing"
# Assinatura do patch 02 no jar (string de property usada em CdpWebDriver).
INPUT_MODE_PROP="maestro.web.input.mode"
# Assinatura do patch 03 no jar.
POINTER_MOVE_PROP="maestro.web.pointer.move.ms"
# Assinatura do patch 04 no jar (modo seletivo do pointer move).
POINTER_MOVE_MODE_PROP="maestro.web.pointer.move.mode"

# Properties do driver Web que o shim liga: sistema:variável de ambiente:default. Os defaults
# ficam gravados no shim e no .fork-meta; trocá-los não exige recompilar o jar.
FORK_PROPS=(
  "maestro.web.js.sleep.ms:MAESTRO_WEB_JS_SLEEP_MS:0"
  "maestro.web.js.inject.sleep.ms:MAESTRO_WEB_JS_INJECT_SLEEP_MS:50"
  "maestro.web.input.mode:MAESTRO_WEB_INPUT_MODE:bulk"
  "maestro.web.input.delay.ms:MAESTRO_WEB_INPUT_DELAY_MS:0"
  "maestro.web.erase.selectall:MAESTRO_WEB_ERASE_SELECTALL:true"
  "maestro.web.pointer.move.ms:MAESTRO_WEB_POINTER_MOVE_MS:300"
  "maestro.web.pointer.move.mode:MAESTRO_WEB_POINTER_MOVE_MODE:selective"
  "maestro.web.pointer.move.input.ms:MAESTRO_WEB_POINTER_MOVE_INPUT_MS:"
  "maestro.web.settle.poll.ms:MAESTRO_WEB_SETTLE_POLL_MS:50"
)
PROP_NAMES=()
ENV_NAMES=()
PROP_DEFAULTS=()

usage() {
  cat >&2 <<'EOF'
Uso: bash e2e-maestro/scripts/maestro-fork.sh [--status|--clean [--all]|--force]

  (sem args)  Compila o fork no cache compartilhado ${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork
              (clona o fonte v2.13.0 na primeira vez).
  --status    Mostra versão, caminho, sleeps e se o jar é o do fork.
  --clean     Remove a cópia do fork (cache e eventual cópia legada em .runs/).
  --all       Com --clean, remove também o fonte e o JDK cacheados.
  --force     Recompila mesmo que a cópia já exista.

Variáveis: MAESTRO_HOME (default ~/.maestro),
           E2E_FORK_DIR (default ${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/maestro-fork),
           MAESTRO_FORK_SRC (default .../e2e-maestro/maestro-src), MAESTRO_FORK_JDK17,
           MAESTRO_WEB_JS_SLEEP_MS (default 0; 50 = valor conservador anterior),
           MAESTRO_WEB_JS_INJECT_SLEEP_MS (default 50),
           MAESTRO_WEB_INPUT_MODE (default bulk; "char" = loop antigo),
           MAESTRO_WEB_INPUT_DELAY_MS (default 0; só no modo "char"),
           MAESTRO_WEB_ERASE_SELECTALL (default true; false = só backspaces),
           MAESTRO_WEB_POINTER_MOVE_MS (default 300; upstream 400),
           MAESTRO_WEB_POINTER_MOVE_MODE (default selective; fixed = delay em todo tap),
           MAESTRO_WEB_POINTER_MOVE_INPUT_MS (default = MAESTRO_WEB_POINTER_MOVE_MS),
           MAESTRO_WEB_SETTLE_POLL_MS (default 50; upstream 200).
EOF
}

die() { echo "ERRO: $*" >&2; exit 1; }

# Migra um diretório do layout antigo ($E2E_ROOT/.runs/...) para o cache compartilhado.
# Best-effort: nunca apaga o legado sem antes copiá-lo, e nunca sobrescreve um destino
# existente. Se falhar, o build apenas reconstrói a partir do zero no cache.
migrate_legacy_dir() {
  local legacy="$1" dest="$2" label="$3"
  [[ -d "$legacy" && ! -e "$dest" ]] || return 1
  mkdir -p "$(dirname "$dest")" 2>/dev/null || return 1
  if mv -- "$legacy" "$dest" 2>/dev/null; then
    echo "Migrado ($label): $legacy -> $dest" >&2
    return 0
  fi
  if cp -a -- "$legacy/." "$dest/" 2>/dev/null; then
    rm -rf -- "$legacy"
    echo "Migrado ($label): $legacy -> $dest" >&2
    return 0
  fi
  rm -rf -- "$dest" 2>/dev/null
  echo "Aviso: não foi possível migrar $legacy para $dest; o cache será reconstruído." >&2
  return 1
}

# Overrides explícitos (E2E_FORK_DIR/MAESTRO_FORK_SRC) nunca são migrados: só o default é
# adotado a partir do layout antigo.
adopt_legacy_caches() {
  if [[ -z "${E2E_FORK_DIR:-}" ]]; then
    migrate_legacy_dir "$LEGACY_OUT" "$OUT" "fork"
  fi
  if [[ -z "${MAESTRO_FORK_SRC:-}" ]]; then
    migrate_legacy_dir "$LEGACY_SRC" "$SRC_DIR" "fonte"
  fi
  migrate_legacy_dir "$LEGACY_TOOLCHAIN_DIR" "$TOOLCHAIN_DIR" "JDK"
  return 0
}

version_of() {
  "$1" --version 2>/dev/null | tail -n1 | tr -d '\r'
}

is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

# O jar do fork carrega o marcador do probe no CdpWebDriver — é a assinatura do patch 01 —, a
# property de input (patch 02), a property do pointer move (patch 03) e a do modo seletivo
# (patch 04).
jar_is_fork() {
  local jar="${1:-$OUT/lib/maestro-client.jar}"
  [[ -f "$jar" ]] || return 1
  unzip -p "$jar" maestro/drivers/CdpWebDriver.class 2>/dev/null | grep -qa "$MARKER" || return 1
  unzip -p "$jar" maestro/drivers/CdpWebDriver.class 2>/dev/null | grep -qa "$INPUT_MODE_PROP" || return 1
  unzip -p "$jar" maestro/drivers/CdpWebDriver.class 2>/dev/null | grep -qa "$POINTER_MOVE_PROP" || return 1
  unzip -p "$jar" maestro/drivers/CdpWebDriver.class 2>/dev/null | grep -qa "$POINTER_MOVE_MODE_PROP"
}

# Hash do conjunto de patches: qualquer mudança em qualquer um deles força recompilação.
patch_hash() {
  local p
  for p in "${PATCHES[@]}"; do
    [[ -f "$p" ]] || die "patch não encontrado: $p"
    sha256sum "$p"
  done | sha256sum | awk '{print $1}'
}

patches_label() {
  local p names=()
  for p in "${PATCHES[@]}"; do names+=("$(basename "$p")"); done
  (IFS=,; echo "${names[*]}")
}

# Lê FORK_PROPS, aplica overrides do ambiente (MAESTRO_*), valida e guarda em PROP_*/ENV_*/DEFAULTS.
resolve_defaults() {
  PROP_NAMES=(); ENV_NAMES=(); PROP_DEFAULTS=()
  local spec prop env def value
  for spec in "${FORK_PROPS[@]}"; do
    IFS=: read -r prop env def <<<"$spec"
    value="${!env:-$def}"
    case "$prop" in
      # Opcional: vazio = herda pointer.move.ms (quem decide é o driver).
      "maestro.web.pointer.move.input.ms")
        [[ -z "$value" ]] || is_number "$value" \
          || die "$env deve ser inteiro >= 0 ou vazio (herda MAESTRO_WEB_POINTER_MOVE_MS); recebido '$value'"
        ;;
      "maestro.web.pointer.move.mode")
        [[ "$value" == "fixed" || "$value" == "selective" ]] \
          || die "$env deve ser 'fixed' ou 'selective' (recebido '$value')"
        ;;
      *".ms")
        is_number "$value" || die "$env deve ser inteiro >= 0 (recebido '$value')"
        ;;
      "maestro.web.input.mode")
        [[ "$value" == "bulk" || "$value" == "char" ]] \
          || die "$env deve ser 'bulk' ou 'char' (recebido '$value')"
        ;;
      "maestro.web.erase.selectall")
        [[ "$value" == "true" || "$value" == "false" ]] \
          || die "$env deve ser 'true' ou 'false' (recebido '$value')"
        ;;
    esac
    PROP_NAMES+=("$prop")
    ENV_NAMES+=("$env")
    PROP_DEFAULTS+=("$value")
  done
}

# Defaults do .fork-meta que ainda valem? (jar não precisa recompilar para trocá-los)
meta_defaults_match() {
  local i key current
  [[ -f "$OUT/.fork-meta" ]] || return 1
  for i in "${!PROP_NAMES[@]}"; do
    key="${PROP_NAMES[$i]}"
    current="$(sed -n "s/^${key//./\\.}=//p" "$OUT/.fork-meta")"
    [[ "$current" == "${PROP_DEFAULTS[$i]}" ]] || return 1
  done
  return 0
}

# Lista "prop=valor" dos defaults que divergem do .fork-meta, para a mensagem de atualização.
changed_defaults_label() {
  local i key current out=""
  for i in "${!PROP_NAMES[@]}"; do
    key="${PROP_NAMES[$i]}"
    current="$(sed -n "s/^${key//./\\.}=//p" "$OUT/.fork-meta" 2>/dev/null)"
    if [[ "$current" != "${PROP_DEFAULTS[$i]}" ]]; then
      out+="${out:+, }${ENV_NAMES[$i]}=${PROP_DEFAULTS[$i]}"
    fi
  done
  echo "${out:-defaults}"
}

# Defaults efetivos gravados no shim, para o resumo final do build.
effective_defaults_label() {
  local i out=""
  for i in "${!PROP_NAMES[@]}"; do
    out+="${out:+, }${ENV_NAMES[$i]}=${PROP_DEFAULTS[$i]}"
  done
  echo "$out"
}

meta_field() { sed -n "s/^$1=//p" "$OUT/.fork-meta" 2>/dev/null; }

find_jdk17() {
  local candidates=() d v
  [[ -n "${MAESTRO_FORK_JDK17:-}" ]] && candidates+=("$MAESTRO_FORK_JDK17")
  candidates+=("$JDK_CACHE")
  for d in /usr/lib/jvm/*17* /usr/lib/jvm/*-17-* /opt/*17*/ /opt/*/jbr; do
    [[ -d "$d" ]] && candidates+=("$d")
  done
  if command -v javac >/dev/null 2>&1; then
    candidates+=("$(dirname "$(dirname "$(readlink -f "$(command -v javac)")")")")
  fi
  for d in "${candidates[@]}"; do
    [[ -x "$d/bin/javac" && -x "$d/bin/java" ]] || continue
    v="$("$d/bin/javac" -version 2>&1 | awk '{print $2}')"
    if [[ "$v" == 17.* ]]; then
      echo "$d"
      return 0
    fi
  done
  return 1
}

download_jdk17() {
  command -v curl >/dev/null 2>&1 || die "JDK 17 não encontrado e curl indisponível para baixá-lo."
  echo "Baixando Temurin JDK 17 para $JDK_CACHE (~190 MB, uma única vez)..." >&2
  mkdir -p "$TOOLCHAIN_DIR" || die "não foi possível criar $TOOLCHAIN_DIR"
  local tmp tarball extracted
  tmp="$(mktemp -d "$TOOLCHAIN_DIR/.jdk17.XXXXXX")" || die "mktemp falhou"
  tarball="$tmp/jdk17.tar.gz"
  if ! curl -fsSL -o "$tarball" \
    "https://api.adoptium.net/v3/binary/latest/17/ga/linux/x64/jdk/hotspot/normal/eclipse"; then
    rm -rf "$tmp"
    die "download do JDK 17 falhou (rede?). Defina MAESTRO_FORK_JDK17=/caminho/do/jdk17."
  fi
  tar -xzf "$tarball" -C "$tmp" || { rm -rf "$tmp"; die "não foi possível extrair o JDK 17"; }
  extracted="$(find "$tmp" -maxdepth 1 -type d -name 'jdk-17*' | head -1)"
  [[ -n "$extracted" ]] || { rm -rf "$tmp"; die "tarball do JDK 17 em formato inesperado"; }
  rm -rf "$JDK_CACHE"
  mv "$extracted" "$JDK_CACHE" || { rm -rf "$tmp"; die "não foi possível instalar o JDK 17"; }
  rm -rf "$tmp"
  echo "JDK 17 em $JDK_CACHE" >&2
}

ensure_source() {
  local force="${1:-0}" i p
  if [[ -d "$SRC_DIR/.git" ]]; then
    local head
    head="$(git -C "$SRC_DIR" describe --tags --exact-match 2>/dev/null || true)"
    if [[ "$head" != "v$EXPECTED_VERSION" || "$force" == "1" ]]; then
      echo "Fonte em $SRC_DIR não está em v$EXPECTED_VERSION; re-clonando." >&2
      rm -rf "$SRC_DIR"
    fi
  fi
  if [[ ! -d "$SRC_DIR/.git" ]]; then
    echo "Clonando Maestro v$EXPECTED_VERSION (depth 1) em $SRC_DIR..." >&2
    rm -rf "$SRC_DIR"
    mkdir -p "$(dirname "$SRC_DIR")"
    git clone --quiet --depth 1 --branch "v$EXPECTED_VERSION" "$MAESTRO_REPO" "$SRC_DIR" \
      || die "git clone do Maestro falhou"
  fi
  # Aplica os patches de forma idempotente: reverte o que estiver aplicado (da última para a
  # primeira), limpa a árvore e aplica todos na ordem declarada em PATCHES.
  for ((i = ${#PATCHES[@]} - 1; i >= 0; i--)); do
    p="${PATCHES[$i]}"
    if git -C "$SRC_DIR" apply --reverse --check "$p" >/dev/null 2>&1; then
      git -C "$SRC_DIR" apply --reverse "$p" || die "não foi possível reverter $(basename "$p")"
    fi
  done
  git -C "$SRC_DIR" checkout -- . || die "não foi possível limpar a árvore do fonte"
  for p in "${PATCHES[@]}"; do
    git -C "$SRC_DIR" apply "$p" || die "não foi possível aplicar $p"
  done
}

build_jar() {
  local jdk="$1"
  echo "Compilando :maestro-client:jar com $jdk ..." >&2
  (
    cd "$SRC_DIR" || exit 1
    JAVA_HOME="$jdk" PATH="$jdk/bin:$PATH" ./gradlew :maestro-client:jar --console=plain
  ) >>"$BUILD_LOG" 2>&1
  local rc=$?
  if [[ $rc -ne 0 ]]; then
    tail -30 "$BUILD_LOG" >&2
    die "build falhou (exit $rc); log completo em $BUILD_LOG"
  fi
  local jar
  jar="$(find "$SRC_DIR/maestro-client/build/libs" -maxdepth 1 -name 'maestro-client*.jar' \
    ! -name '*-sources.jar' ! -name '*-javadoc.jar' | head -1)"
  [[ -n "$jar" && -f "$jar" ]] || die "jar compilado não encontrado em $SRC_DIR/maestro-client/build/libs"
  echo "$jar"
}

write_launcher_shim() {
  local i flags=""
  for i in "${!PROP_NAMES[@]}"; do
    flags+=" -D${PROP_NAMES[$i]}=\${${ENV_NAMES[$i]}:-${PROP_DEFAULTS[$i]}}"
  done
  cat >"$OUT/bin/maestro" <<EOF
#!/usr/bin/env bash
# Shim do fork: liga as properties do driver Web e delega para o launcher original do Gradle.
# Os valores entre chaves são os defaults gravados no build; variáveis de ambiente vencem.
export MAESTRO_OPTS="\${MAESTRO_OPTS:-}$flags"
exec "\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)/maestro-launcher" "\$@"
EOF
  chmod +x "$OUT/bin/maestro"
}

write_meta() {
  local built_at="$1" i
  {
    echo "maestro_version=$EXPECTED_VERSION"
    echo "patch_sha256=$(patch_hash)"
    echo "patches=$(patches_label)"
    for i in "${!PROP_NAMES[@]}"; do
      echo "${PROP_NAMES[$i]}=${PROP_DEFAULTS[$i]}"
    done
    echo "built_at=$built_at"
  } >"$OUT/.fork-meta"
}

assemble() {
  local built_jar="$1"
  rm -rf "$OUT"
  mkdir -p "$OUT/bin" "$OUT/lib"

  cp "$MAESTRO_HOME/bin/maestro" "$OUT/bin/maestro-launcher" || die "launcher do Maestro não encontrado"
  chmod +x "$OUT/bin/maestro-launcher"
  [[ -f "$MAESTRO_HOME/bin/maestro.bat" ]] && cp "$MAESTRO_HOME/bin/maestro.bat" "$OUT/bin/"
  [[ -f "$MAESTRO_HOME/bin/jvm-version.jar" ]] && cp "$MAESTRO_HOME/bin/jvm-version.jar" "$OUT/bin/"

  local jar base
  for jar in "$MAESTRO_HOME"/lib/*.jar; do
    base="$(basename "$jar")"
    [[ "$base" == "maestro-client.jar" ]] && continue
    ln -s "$jar" "$OUT/lib/$base"
  done
  cp "$built_jar" "$OUT/lib/maestro-client.jar" || die "não foi possível copiar o jar do fork"

  write_launcher_shim
  write_meta "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

build() {
  local force="${1:-0}" p
  command -v unzip >/dev/null 2>&1 || die "unzip é necessário para montar e validar o jar"
  [[ -x "$MAESTRO_HOME/bin/maestro" ]] || die "Maestro não encontrado em $MAESTRO_HOME/bin/maestro"
  [[ -f "$SRC_JAR" ]] || die "$SRC_JAR não existe"
  for p in "${PATCHES[@]}"; do
    [[ -f "$p" ]] || die "patch não encontrado: $p"
  done

  local src_version
  src_version="$(version_of "$MAESTRO_HOME/bin/maestro")"
  if [[ "$src_version" != "$EXPECTED_VERSION" ]]; then
    die "o fork foi validado na $EXPECTED_VERSION; versão encontrada: '$src_version'."
  fi

  resolve_defaults
  # Cópia legada em .runs/: adota o cache antigo antes de decidir se precisa recompilar.
  adopt_legacy_caches

  if [[ "$force" != "1" && -x "$OUT/bin/maestro" && -f "$OUT/.fork-meta" ]] && jar_is_fork; then
    local meta_patch meta_built
    meta_patch="$(meta_field patch_sha256)"
    meta_built="$(meta_field built_at)"
    if [[ "$meta_patch" == "$(patch_hash)" ]]; then
      if meta_defaults_match; then
        echo "Cópia fork já existe e está atualizada: $OUT"
      else
        # As properties são só defaults do shim; trocá-las não exige recompilar o jar.
        local refreshed
        refreshed="$(changed_defaults_label)"
        write_launcher_shim
        write_meta "$meta_built"
        echo "Defaults atualizados ($refreshed); jar mantido."
      fi
      echo "MAESTRO_BIN=$OUT/bin/maestro"
      return 0
    fi
    echo "Cópia existente desatualizada (patch diferente); recompilando." >&2
  fi

  mkdir -p "$(dirname "$BUILD_LOG")" || die "não foi possível criar $(dirname "$BUILD_LOG")"
  : >"$BUILD_LOG"
  echo "== maestro-fork $(date -u +%FT%TZ) ==" >>"$BUILD_LOG"

  ensure_source "$force"

  local jdk
  jdk="$(find_jdk17)" || {
    download_jdk17
    jdk="$(find_jdk17)" || die "JDK 17 continua indisponível após o download"
  }
  echo "JDK 17: $jdk" >>"$BUILD_LOG"

  local built_jar
  built_jar="$(build_jar "$jdk")" || exit 1

  assemble "$built_jar"

  local v
  v="$(version_of "$OUT/bin/maestro")"
  [[ "$v" == "$EXPECTED_VERSION" ]] || die "a cópia do fork não respondeu $EXPECTED_VERSION (retornou '$v')"
  jar_is_fork || die "o jar montado não contém os patches do fork"

  echo "$SRC_DIR" >"$OUT/.source"
  echo "OK: $OUT (patches $(patch_hash | cut -c1-12); $(effective_defaults_label))"
  echo "MAESTRO_BIN=$OUT/bin/maestro"
}

status() {
  echo "Maestro de origem: $MAESTRO_HOME ($(version_of "$MAESTRO_HOME/bin/maestro" 2>/dev/null || echo '?'))"
  if [[ -x "$OUT/bin/maestro" ]]; then
    echo "Cópia fork:       $OUT ($(version_of "$OUT/bin/maestro" 2>/dev/null || echo '?'))"
    if [[ -f "$OUT/.fork-meta" ]]; then
      sed 's/^/  /' "$OUT/.fork-meta"
    fi
    if jar_is_fork; then
      echo "Patches:          aplicados (injeção única + sleeps configuráveis + input em bloco + eraseText com Ctrl+A + tap/settle rápidos + caches CDP + pointer move seletivo)"
    else
      echo "Patches:          NÃO aplicados (jar sem o marcador, sem o patch de input, sem o patch 03 ou sem o patch 04)"
      return 1
    fi
    if [[ -d "$SRC_DIR/.git" ]]; then
      echo "Fonte cacheado:   $SRC_DIR"
    fi
    if [[ -x "$LEGACY_OUT/bin/maestro" ]]; then
      echo "Cópia legada:     $LEGACY_OUT (migrada no próximo build; run-flow.sh ainda a usa)"
    fi
    echo "Usar com:         MAESTRO_BIN=$OUT/bin/maestro"
    echo "Runtime:          MAESTRO_WEB_JS_SLEEP_MS / MAESTRO_WEB_JS_INJECT_SLEEP_MS /"
    echo "                  MAESTRO_WEB_INPUT_MODE / MAESTRO_WEB_INPUT_DELAY_MS /"
    echo "                  MAESTRO_WEB_ERASE_SELECTALL / MAESTRO_WEB_POINTER_MOVE_MS /"
    echo "                  MAESTRO_WEB_POINTER_MOVE_MODE / MAESTRO_WEB_POINTER_MOVE_INPUT_MS /"
    echo "                  MAESTRO_WEB_SETTLE_POLL_MS"
  else
    echo "Cópia fork:       não criada"
    if [[ -x "$LEGACY_OUT/bin/maestro" ]]; then
      echo "Cópia legada:     $LEGACY_OUT (compilada em .runs/; rode o script sem args para migrar)"
    fi
    return 1
  fi
}

MODE="build"
FORCE=0
ALL=0
for arg in "$@"; do
  case "$arg" in
    --status) MODE="status" ;;
    --clean) MODE="clean" ;;
    --all) ALL=1 ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done

case "$MODE" in
  build)
    build "$FORCE"
    ;;
  status)
    status
    ;;
  clean)
    _removed=0
    for _dir in "$OUT" "$LEGACY_OUT"; do
      [[ -e "$_dir" ]] || continue
      rm -rf "$_dir"
      echo "Removido: $_dir"
      _removed=1
    done
    unset _dir
    [[ "$_removed" == "1" ]] || echo "Nada para remover: $OUT"
    unset _removed
    if [[ "$ALL" == "1" ]]; then
      rm -rf "$SRC_DIR" "$TOOLCHAIN_DIR" "$LEGACY_SRC" "$LEGACY_TOOLCHAIN_DIR" "$BUILD_LOG"
      echo "Removido: $SRC_DIR"
      echo "Removido: $TOOLCHAIN_DIR"
      rmdir "$CACHE_ROOT" 2>/dev/null || true
    else
      echo "Cache mantido: $SRC_DIR e $TOOLCHAIN_DIR (use --clean --all para remover)."
    fi
    ;;
esac
