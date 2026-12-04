#!/usr/bin/env bash
# Lista os identifiers de `Semantics` removidos/renomeados num diff do front e os
# flows do e2e-maestro que ainda os usam (para a seção "E2E impactado" do PR).
#
# Uso:
#   bash e2e-maestro/scripts/e2e-impactado.sh <base>..<head> [front_dir]
#   bash e2e-maestro/scripts/e2e-impactado.sh origin/feature/x..HEAD ../flutter-workshop-front
#
# front_dir default: FRONT_DIR do .env. Considera `identifier: '...'` e
# `semanticsIdentifier: '...'` em lib/**.dart: um id some do diff (linha "-") e
# não reaparece em nenhuma linha "+" nem em lib/ no head. Ids interpolados ('page.card.$id') viram o
# prefixo literal ('page.card.'). É heurístico: rotas, textos e endpoints
# alterados continuam exigindo grep manual em flows/.
# Saída 0 = nenhum flow afetado; 1 = há flows afetados; 2 = erro de uso.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0" >&2
  exit 2
}

[[ $# -ge 1 && "$1" == *..* ]] || usage
RANGE="$1"
REPO="${2:-$FRONT_DIR}"
HEAD_REF="${RANGE##*..}"
HEAD_REF="${HEAD_REF:-HEAD}"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || { echo "[e2e-impactado] não é repo git: $REPO" >&2; exit 2; }

DIFF="$(git -C "$REPO" diff --unified=0 "$RANGE" -- 'lib/**.dart' 'lib/*.dart')"

extract_ids() {
  # $1 = "-" ou "+": ids citados nas linhas desse lado do diff. Pega o literal
  # na mesma linha de `identifier:` ou na linha seguinte (argumento quebrado).
  # Ids interpolados viram o maior trecho literal ('$p.badge.$i' -> '.badge.').
  grep -E "^[$1][^-+]" <<<"$DIFF" | awk '
    function emit(lit,   n, parts, i, best) {
      gsub(/\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*/, "\001", lit)
      n = split(lit, parts, "\001"); best = ""
      for (i = 1; i <= n; i++) if (length(parts[i]) > length(best)) best = parts[i]
      if (length(best) >= 4) print best
    }
    function literal(line) {
      if (match(line, /[\047"][^\047"]+[\047"]/)) return substr(line, RSTART + 1, RLENGTH - 2)
      return ""
    }
    {
      line = substr($0, 2)
      if (pending) { pending = 0; lit = literal(line); if (lit != "") emit(lit); next }
      if (match(line, /(semanticsIdentifier|identifier)[[:space:]]*:/)) {
        rest = substr(line, RSTART + RLENGTH); lit = literal(rest)
        if (lit != "") emit(lit); else if (rest ~ /^[[:space:]]*$/) pending = 1
      }
    }' | sort -u || true
}

REMOVED="$(comm -23 <(extract_ids -) <(extract_ids +))"
if [[ -z "$REMOVED" ]]; then
  echo "E2E impactado: nenhum identifier de Semantics removido/renomeado em $RANGE."
  exit 0
fi

rc=0
echo "Identifiers removidos/renomeados em $RANGE:"
while IFS= read -r id; do
  [[ -n "$id" ]] || continue
  # Ainda citado em lib/ no head (ex.: só mudou de arquivo): não é remoção.
  if git -C "$REPO" grep -qF -- "'$id" "$HEAD_REF" -- lib 2>/dev/null; then
    continue
  fi
  files="$(grep -rlF -- "$id" "$E2E_ROOT/flows" 2>/dev/null | sed "s|^$E2E_ROOT/||" | sort || true)"
  if [[ -n "$files" ]]; then
    rc=1
    echo "  $id"
    sed 's/^/      -> /' <<<"$files"
  else
    echo "  $id (nenhum flow)"
  fi
done <<<"$REMOVED"
exit "$rc"
