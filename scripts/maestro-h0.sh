#!/usr/bin/env bash
# H0: cria uma cópia local do Maestro com o patch de performance do driver Web.
#
# O patch troca duas constantes do `maestro-client.jar` (Maestro 2.13.0):
#   - CdpWebDriver$executeJS$1: sleep fixo de 100 ms -> 50 ms antes de cada avaliação JS;
#   - CdpWebDriver.eraseText: sleep final de 1000 ms -> 100 ms.
# Tudo o mais (pointer move de 400 ms, scroll de 3000 ms) fica intacto: são load-bearing.
# 20 ms é mais rápido, mas quebrou 2 flows do loteA; 50 ms passou o loteA inteiro.
#
# Variável: H0_JS_SLEEP_MS (default 50).
#
# A cópia fica em .runs/maestro-h0 (bin copiado, lib com symlinks e só o
# maestro-client.jar patchado). Nada em ~/.maestro é alterado.
#
# Uso:
#   bash e2e-maestro/scripts/maestro-h0.sh            # cria/atualiza a cópia
#   bash e2e-maestro/scripts/maestro-h0.sh --status   # mostra o estado
#   bash e2e-maestro/scripts/maestro-h0.sh --clean    # remove a cópia
#   bash e2e-maestro/scripts/maestro-h0.sh --force    # recria mesmo se existir
#
# Depois use:
#   MAESTRO_BIN=e2e-maestro/.runs/maestro-h0/bin/maestro \
#     bash e2e-maestro/scripts/run-flows.sh <grupo> <cenario|none> <flows...>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
E2E_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MAESTRO_HOME="${MAESTRO_HOME:-$HOME/.maestro}"
OUT="${E2E_H0_DIR:-$E2E_ROOT/.runs/maestro-h0}"
SRC_JAR="$MAESTRO_HOME/lib/maestro-client.jar"
DST_JAR="$OUT/lib/maestro-client.jar"
EXPECTED_VERSION="2.13.0"

usage() {
  cat >&2 <<'EOF'
Uso: bash e2e-maestro/scripts/maestro-h0.sh [--status|--clean|--force]

  (sem args)  Cria/atualiza .runs/maestro-h0 com o patch H0.
  --status    Mostra versão, caminho e se o patch está aplicado.
  --clean     Remove a cópia patchada.
  --force     Recria a cópia mesmo que ela já exista.

Variáveis: MAESTRO_HOME (default ~/.maestro), E2E_H0_DIR (default .runs/maestro-h0),
           H0_JS_SLEEP_MS (default 50; 20 é mais rápido, mas quebrou 2 flows do loteA).
EOF
}

version_of() {
  "$1" --version 2>/dev/null | tail -n1 | tr -d '\r'
}

patch_applied() {
  [[ -f "$DST_JAR" ]] || return 1
  python3 - "$DST_JAR" <<'PY' >/dev/null 2>&1
import struct, sys, zipfile
path = sys.argv[1]
def longs(data):
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise SystemExit(1)
    count = struct.unpack_from(">H", data, 8)[0]
    off, i, found = 10, 1, {}
    while i < count:
        tag = data[off]; off += 1
        if tag == 1:
            off += 2 + struct.unpack_from(">H", data, off)[0]
        elif tag in (3, 4):
            off += 4
        elif tag in (5, 6):
            if tag == 5:
                value = struct.unpack_from(">q", data, off)[0]
                found[value] = found.get(value, 0) + 1
            off += 8; i += 1
        elif tag in (7, 8, 16, 19, 20):
            off += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            off += 4
        elif tag == 15:
            off += 3
        else:
            raise SystemExit(1)
        i += 1
    return found
with zipfile.ZipFile(path) as z:
    ex = longs(z.read("maestro/drivers/CdpWebDriver$executeJS$1.class"))
    cdp = longs(z.read("maestro/drivers/CdpWebDriver.class"))
    candidates = [v for v, n in ex.items() if 1 <= v < 100 and n == 1]
    if len(candidates) != 1 or ex.get(100, 0) != 0:
        raise SystemExit(1)
    if cdp.get(100) != 1 or cdp.get(1000, 0) != 0:
        raise SystemExit(1)
PY
}

patched_js_sleep() {
  python3 - "$DST_JAR" <<'PY'
import struct, sys, zipfile
data = zipfile.ZipFile(sys.argv[1]).read("maestro/drivers/CdpWebDriver$executeJS$1.class")
count = struct.unpack_from(">H", data, 8)[0]
off, i, found = 10, 1, {}
while i < count:
    tag = data[off]; off += 1
    if tag == 1:
        off += 2 + struct.unpack_from(">H", data, off)[0]
    elif tag in (3, 4):
        off += 4
    elif tag in (5, 6):
        if tag == 5:
            value = struct.unpack_from(">q", data, off)[0]
            found[value] = found.get(value, 0) + 1
        off += 8; i += 1
    elif tag in (7, 8, 16, 19, 20):
        off += 2
    elif tag in (9, 10, 11, 12, 17, 18):
        off += 4
    elif tag == 15:
        off += 3
    else:
        raise SystemExit(1)
    i += 1
candidates = [v for v, n in found.items() if 1 <= v < 100 and n == 1]
if len(candidates) != 1:
    raise SystemExit(1)
print(candidates[0])
PY
}

build() {
  [[ -x "$MAESTRO_HOME/bin/maestro" ]] || { echo "ERRO: Maestro não encontrado em $MAESTRO_HOME/bin/maestro" >&2; exit 1; }
  [[ -f "$SRC_JAR" ]] || { echo "ERRO: $SRC_JAR não existe" >&2; exit 1; }

  local js_sleep="${H0_JS_SLEEP_MS:-50}"
  if ! [[ "$js_sleep" =~ ^[0-9]+$ ]] || (( js_sleep < 1 || js_sleep > 99 )); then
    echo "ERRO: H0_JS_SLEEP_MS deve ser um inteiro entre 1 e 99 (default 50)." >&2
    exit 1
  fi

  local src_version
  src_version="$(version_of "$MAESTRO_HOME/bin/maestro")"
  if [[ "$src_version" != "$EXPECTED_VERSION" ]]; then
    echo "ERRO: H0 foi validado na $EXPECTED_VERSION; versão encontrada: '$src_version'." >&2
    echo "      Ajuste as constantes antes de usar (ou rode com --force se souber o que está fazendo)." >&2
    [[ "${H0_FORCE:-0}" == "1" ]] || exit 1
  fi

  rm -rf "$OUT"
  mkdir -p "$OUT/bin" "$OUT/lib"

  cp "$MAESTRO_HOME/bin/maestro" "$MAESTRO_HOME/bin/maestro.bat" "$MAESTRO_HOME/bin/jvm-version.jar" "$OUT/bin/"
  chmod +x "$OUT/bin/maestro"

  local jar base
  for jar in "$MAESTRO_HOME"/lib/*.jar; do
    base="$(basename "$jar")"
    [[ "$base" == "maestro-client.jar" ]] && continue
    ln -s "$jar" "$OUT/lib/$base"
  done

  python3 - "$SRC_JAR" "$DST_JAR" "$js_sleep" <<'PY'
import struct
import sys
import zipfile

src, dst = sys.argv[1], sys.argv[2]
js_sleep = int(sys.argv[3])
# executeJS: 100 -> js_sleep ms; eraseText: 1000 -> 100 ms.
targets = {
    "maestro/drivers/CdpWebDriver$executeJS$1.class": (100, js_sleep),
    "maestro/drivers/CdpWebDriver.class": (1000, 100),
}

def long_offsets(data):
    if data[:4] != b"\xca\xfe\xba\xbe":
        raise SystemExit("class file inválido")
    count = struct.unpack_from(">H", data, 8)[0]
    off, i, found = 10, 1, {}
    while i < count:
        tag = data[off]; off += 1
        if tag == 1:
            off += 2 + struct.unpack_from(">H", data, off)[0]
        elif tag in (3, 4):
            off += 4
        elif tag in (5, 6):
            if tag == 5:
                value = struct.unpack_from(">q", data, off)[0]
                found.setdefault(value, []).append(off)
            off += 8; i += 1
        elif tag in (7, 8, 16, 19, 20):
            off += 2
        elif tag in (9, 10, 11, 12, 17, 18):
            off += 4
        elif tag == 15:
            off += 3
        else:
            raise SystemExit(f"tag de constant pool não suportada: {tag}")
        i += 1
    return found

patched = {}
with zipfile.ZipFile(src) as zin, zipfile.ZipFile(dst, "w") as zout:
    for info in zin.infolist():
        data = bytearray(zin.read(info.filename))
        if info.filename in targets:
            old, new = targets[info.filename]
            offsets = long_offsets(data)
            if len(offsets.get(old, [])) != 1:
                raise SystemExit(f"{info.filename}: esperava 1 constante {old}, achei {len(offsets.get(old, []))}")
            for off in offsets[old]:
                data[off:off + 8] = struct.pack(">q", new)
            patched[info.filename] = (old, new)
        zout.writestr(info, data)

if set(patched) != set(targets):
    raise SystemExit(f"classes não encontradas: {set(targets) - set(patched)}")
print(f"patch aplicado: {patched['maestro/drivers/CdpWebDriver$executeJS$1.class'][0]}"
      f" -> {patched['maestro/drivers/CdpWebDriver$executeJS$1.class'][1]} ms (executeJS), "
      f"{patched['maestro/drivers/CdpWebDriver.class'][0]}"
      f" -> {patched['maestro/drivers/CdpWebDriver.class'][1]} ms (eraseText)")
PY

  local v
  v="$(version_of "$OUT/bin/maestro")"
  if [[ "$v" != "$EXPECTED_VERSION" ]]; then
    echo "ERRO: a cópia não respondeu com a versão $EXPECTED_VERSION (retornou '$v')." >&2
    exit 1
  fi
  patch_applied || { echo "ERRO: o patch não foi aplicado corretamente." >&2; exit 1; }

  echo "$OUT" > "$OUT/.source"
  echo "OK: $OUT"
  echo "MAESTRO_BIN=$OUT/bin/maestro"
}

status() {
  echo "Maestro de origem: $MAESTRO_HOME ($(version_of "$MAESTRO_HOME/bin/maestro" 2>/dev/null || echo '?'))"
  if [[ -x "$OUT/bin/maestro" ]]; then
    echo "Cópia H0:        $OUT ($(version_of "$OUT/bin/maestro" 2>/dev/null || echo '?'))"
    if patch_applied; then
      echo "Patch:           aplicado (executeJS $(patched_js_sleep) ms, eraseText 100 ms)"
    else
      echo "Patch:           NÃO aplicado"
      return 1
    fi
    echo "Usar com:        MAESTRO_BIN=$OUT/bin/maestro"
  else
    echo "Cópia H0:        não criada"
    return 1
  fi
}

MODE="build"
H0_FORCE=0
case "${1:-}" in
  "") ;;
  --status) MODE="status" ;;
  --clean) MODE="clean" ;;
  --force) H0_FORCE=1 ;;
  -h|--help) usage; exit 0 ;;
  *) usage; exit 2 ;;
esac

case "$MODE" in
  build)
    if [[ -x "$OUT/bin/maestro" && "$H0_FORCE" != "1" ]]; then
      if patch_applied; then
        echo "Cópia H0 já existe: $OUT"
        echo "MAESTRO_BIN=$OUT/bin/maestro"
        exit 0
      fi
      echo "Cópia existente sem o patch; recriando." >&2
    fi
    build
    ;;
  status)
    status
    ;;
  clean)
    rm -rf "$OUT"
    echo "Removido: $OUT"
    ;;
esac
