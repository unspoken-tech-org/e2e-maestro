#!/usr/bin/env bash
# Fork do Maestro 2.13.0 para o driver Web: injeta o maestro-web.js uma vez por página e
# torna o sleep de JS configurável.
#
# O driver original reavalia os 15.7 KB do maestro-web.js antes de CADA executeJS e dorme
# 100 ms fixos. A cópia H0 (scripts/maestro-h0.sh) só reduziu o sleep para 50 ms por patch
# de constante. Este fork vai além, compilando o maestro-client a partir do fonte v2.13.0
# com um patch pequeno e revisável (scripts/maestro-fork/*.patch):
#
#   1. O script é injetado uma vez por página. O teste de presença viaja na MESMA avaliação
#      da expressão (`typeof window.maestro`), então não custa round-trip extra e não pode
#      divergir da página que executa o comando: navegação/reload/launchApp/clearState
#      derrubam o window.maestro, o probe responde "faltando" e o script é reinjetado.
#   2. Sleep configurável por system property:
#        -Dmaestro.web.js.sleep.ms         (default 50) — antes de cada leitura
#        -Dmaestro.web.js.inject.sleep.ms  (default 50) — logo após (re)injetar
#      O default NÃO é 0: o sleep é load-bearing. A leitura da hierarquia alimenta as
#      coordenadas do tap; sem ele, uma lista que ainda está filtrando é lida com posições
#      antigas e o clique cai no lugar errado. Medido: 0 ms é ~30-35% mais rápido, mas quebra
#      f24_new_order_from_customer_detail de forma determinística (4/4 vermelho com 0 ms,
#      4/4 verde com 50 ms, mesma massa). O launcher do fork traduz MAESTRO_WEB_JS_SLEEP_MS /
#      MAESTRO_WEB_JS_INJECT_SLEEP_MS para essas properties, e respeita MAESTRO_OPTS do chamador.
#   3. eraseText: sleep final 1000 -> 100 ms (mesmo ajuste já validado na H0).
#
# Intocado de propósito (load-bearing): pointer move de 400 ms, scrollToPoint de 3000 ms,
# waitToSettleTimeoutMs.
#
# A cópia fica em .runs/maestro-fork (bin com um shim + lib com symlinks e só o
# maestro-client.jar do fork). Nada em ~/.maestro é alterado. O fonte é clonado em
# .runs/maestro-src e o JDK 17 do build fica em .runs/toolchains (ambos cacheados e
# gitignored).
#
# Uso:
#   bash e2e-maestro/scripts/maestro-fork.sh                  # compila/atualiza a cópia
#   bash e2e-maestro/scripts/maestro-fork.sh --status          # mostra o estado
#   bash e2e-maestro/scripts/maestro-fork.sh --force           # recompila do zero
#   bash e2e-maestro/scripts/maestro-fork.sh --clean           # remove a cópia do fork
#   bash e2e-maestro/scripts/maestro-fork.sh --clean --all     # remove cópia + fonte + JDK
#
# Depois use:
#   MAESTRO_BIN=e2e-maestro/.runs/maestro-fork/bin/maestro \
#     bash e2e-maestro/scripts/run-flows.sh <grupo> <cenario|none> <flows...>
#
# Variáveis: MAESTRO_HOME (default ~/.maestro), E2E_FORK_DIR (default .runs/maestro-fork),
#            MAESTRO_FORK_SRC (default .runs/maestro-src),
#            MAESTRO_FORK_JDK17 (JDK 17 para o build; senão detecta/baixa),
#            MAESTRO_WEB_JS_SLEEP_MS (default 50; 0 é mais rápido, mas quebra 1 flow),
#            MAESTRO_WEB_JS_INJECT_SLEEP_MS (default 50).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MAESTRO_HOME="${MAESTRO_HOME:-$HOME/.maestro}"
OUT="${E2E_FORK_DIR:-$E2E_ROOT/.runs/maestro-fork}"
SRC_DIR="${MAESTRO_FORK_SRC:-$E2E_ROOT/.runs/maestro-src}"
TOOLCHAIN_DIR="$E2E_ROOT/.runs/toolchains"
JDK_CACHE="$TOOLCHAIN_DIR/jdk-17"
BUILD_LOG="$E2E_ROOT/.runs/maestro-fork-build.log"
PATCH="$SCRIPT_DIR/maestro-fork/maestro-2.13.0-inject-web-script-once.patch"
SRC_JAR="$MAESTRO_HOME/lib/maestro-client.jar"
EXPECTED_VERSION="2.13.0"
MAESTRO_REPO="https://github.com/mobile-dev-inc/maestro"
MARKER="__maestroWebScriptMissing"

usage() {
  cat >&2 <<'EOF'
Uso: bash e2e-maestro/scripts/maestro-fork.sh [--status|--clean [--all]|--force]

  (sem args)  Compila o fork em .runs/maestro-fork (clona o fonte v2.13.0 na primeira vez).
  --status    Mostra versão, caminho, sleeps e se o jar é o do fork.
  --clean     Remove a cópia do fork (mantém fonte e JDK cacheados).
  --all       Com --clean, remove também .runs/maestro-src e .runs/toolchains.
  --force     Recompila mesmo que a cópia já exista.

Variáveis: MAESTRO_HOME (default ~/.maestro), E2E_FORK_DIR (default .runs/maestro-fork),
           MAESTRO_FORK_SRC (default .runs/maestro-src), MAESTRO_FORK_JDK17,
           MAESTRO_WEB_JS_SLEEP_MS (default 50; 0 é mais rápido, mas quebra 1 flow),
           MAESTRO_WEB_JS_INJECT_SLEEP_MS (default 50).
EOF
}

die() { echo "ERRO: $*" >&2; exit 1; }

version_of() {
  "$1" --version 2>/dev/null | tail -n1 | tr -d '\r'
}

is_number() { [[ "$1" =~ ^[0-9]+$ ]]; }

# O jar do fork carrega o marcador do probe no CdpWebDriver — é a assinatura do patch.
jar_is_fork() {
  [[ -f "${1:-$OUT/lib/maestro-client.jar}" ]] || return 1
  unzip -p "${1:-$OUT/lib/maestro-client.jar}" maestro/drivers/CdpWebDriver.class 2>/dev/null \
    | grep -qa "$MARKER"
}

patch_hash() { sha256sum "$PATCH" | awk '{print $1}'; }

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
  local force="${1:-0}"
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
  # Aplica o patch de forma idempotente: reverte se já estiver aplicado, depois aplica.
  if git -C "$SRC_DIR" apply --reverse --check "$PATCH" >/dev/null 2>&1; then
    git -C "$SRC_DIR" apply --reverse "$PATCH" || die "não foi possível reverter o patch antigo"
  fi
  git -C "$SRC_DIR" checkout -- . || die "não foi possível limpar a árvore do fonte"
  git -C "$SRC_DIR" apply "$PATCH" || die "não foi possível aplicar $PATCH"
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
  local sleep_ms="$1" inject_ms="$2"
  cat >"$OUT/bin/maestro" <<EOF
#!/usr/bin/env bash
# Shim do fork: liga as properties do driver Web e delega para o launcher original do Gradle.
# Os valores entre chaves são os defaults gravados no build; variáveis de ambiente vencem.
export MAESTRO_OPTS="\${MAESTRO_OPTS:-} -Dmaestro.web.js.sleep.ms=\${MAESTRO_WEB_JS_SLEEP_MS:-$sleep_ms} -Dmaestro.web.js.inject.sleep.ms=\${MAESTRO_WEB_JS_INJECT_SLEEP_MS:-$inject_ms}"
exec "\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)/maestro-launcher" "\$@"
EOF
  chmod +x "$OUT/bin/maestro"
}

write_meta() {
  local sleep_ms="$1" inject_ms="$2" built_at="$3"
  cat >"$OUT/.fork-meta" <<EOF
maestro_version=$EXPECTED_VERSION
patch_sha256=$(patch_hash)
sleep_ms=$sleep_ms
inject_sleep_ms=$inject_ms
built_at=$built_at
EOF
}

assemble() {
  local built_jar="$1" sleep_ms="$2" inject_ms="$3"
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

  write_launcher_shim "$sleep_ms" "$inject_ms"
  write_meta "$sleep_ms" "$inject_ms" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

build() {
  local force="${1:-0}"
  command -v unzip >/dev/null 2>&1 || die "unzip é necessário para montar e validar o jar"
  [[ -x "$MAESTRO_HOME/bin/maestro" ]] || die "Maestro não encontrado em $MAESTRO_HOME/bin/maestro"
  [[ -f "$SRC_JAR" ]] || die "$SRC_JAR não existe"
  [[ -f "$PATCH" ]] || die "patch não encontrado: $PATCH"

  local src_version
  src_version="$(version_of "$MAESTRO_HOME/bin/maestro")"
  if [[ "$src_version" != "$EXPECTED_VERSION" ]]; then
    die "o fork foi validado na $EXPECTED_VERSION; versão encontrada: '$src_version'."
  fi

  local sleep_ms="${MAESTRO_WEB_JS_SLEEP_MS:-50}"
  local inject_ms="${MAESTRO_WEB_JS_INJECT_SLEEP_MS:-50}"
  is_number "$sleep_ms" || die "MAESTRO_WEB_JS_SLEEP_MS deve ser inteiro >= 0 (recebido '$sleep_ms')"
  is_number "$inject_ms" || die "MAESTRO_WEB_JS_INJECT_SLEEP_MS deve ser inteiro >= 0 (recebido '$inject_ms')"

  if [[ "$force" != "1" && -x "$OUT/bin/maestro" && -f "$OUT/.fork-meta" ]] && jar_is_fork; then
    local meta_patch meta_sleep meta_inject meta_built
    meta_patch="$(sed -n 's/^patch_sha256=//p' "$OUT/.fork-meta")"
    meta_sleep="$(sed -n 's/^sleep_ms=//p' "$OUT/.fork-meta")"
    meta_inject="$(sed -n 's/^inject_sleep_ms=//p' "$OUT/.fork-meta")"
    meta_built="$(sed -n 's/^built_at=//p' "$OUT/.fork-meta")"
    if [[ "$meta_patch" == "$(patch_hash)" ]]; then
      if [[ "$meta_sleep" != "$sleep_ms" || "$meta_inject" != "$inject_ms" ]]; then
        # Os sleeps são só defaults do shim; trocá-los não exige recompilar o jar.
        write_launcher_shim "$sleep_ms" "$inject_ms"
        write_meta "$sleep_ms" "$inject_ms" "$meta_built"
        echo "Defaults de sleep atualizados (sleep ${sleep_ms} ms, inject ${inject_ms} ms); jar mantido."
      else
        echo "Cópia fork já existe e está atualizada: $OUT"
      fi
      echo "MAESTRO_BIN=$OUT/bin/maestro"
      return 0
    fi
    echo "Cópia existente desatualizada (patch diferente); recompilando." >&2
  fi

  mkdir -p "$E2E_ROOT/.runs"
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

  assemble "$built_jar" "$sleep_ms" "$inject_ms"

  local v
  v="$(version_of "$OUT/bin/maestro")"
  [[ "$v" == "$EXPECTED_VERSION" ]] || die "a cópia do fork não respondeu $EXPECTED_VERSION (retornou '$v')"
  jar_is_fork || die "o jar montado não contém o patch de injeção única"

  echo "$SRC_DIR" >"$OUT/.source"
  echo "OK: $OUT (patch $(patch_hash | cut -c1-12), sleep ${sleep_ms} ms, inject ${inject_ms} ms)"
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
      echo "Patch:            aplicado (injeção única + sleeps configuráveis + eraseText 100 ms)"
    else
      echo "Patch:            NÃO aplicado"
      return 1
    fi
    if [[ -d "$SRC_DIR/.git" ]]; then
      echo "Fonte cacheado:   $SRC_DIR"
    fi
    echo "Usar com:         MAESTRO_BIN=$OUT/bin/maestro"
    echo "Sleeps em runtime: MAESTRO_WEB_JS_SLEEP_MS / MAESTRO_WEB_JS_INJECT_SLEEP_MS"
  else
    echo "Cópia fork:       não criada"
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
    rm -rf "$OUT"
    echo "Removido: $OUT"
    if [[ "$ALL" == "1" ]]; then
      rm -rf "$SRC_DIR" "$TOOLCHAIN_DIR"
      echo "Removido: $SRC_DIR"
      echo "Removido: $TOOLCHAIN_DIR"
    else
      echo "Cache mantido: $SRC_DIR e $TOOLCHAIN_DIR (use --clean --all para remover)."
    fi
    ;;
esac
