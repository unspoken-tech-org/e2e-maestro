#!/usr/bin/env bash
# Gera CNPJ sintético válido (numérico por padrão, ou alfanumérico com --alpha)
# seguindo a IN RFB 2.229/2024 (ASCII - 48, pesos 5..2 e 6..2).
# Uso:
#   bash workshop-e2e-stack/scripts/cnpjgen.sh          # numérico sem máscara (14 chars)
#   bash workshop-e2e-stack/scripts/cnpjgen.sh --alpha  # alfanumérico sem máscara (14 chars)
#   bash workshop-e2e-stack/scripts/cnpjgen.sh --format # formatado XX.XXX.XXX/XXXX-00
set -euo pipefail

ALPHA=0
FORMAT=0
for arg in "$@"; do
  case "$arg" in
    --alpha) ALPHA=1 ;;
    --format) FORMAT=1 ;;
    *) echo "Uso: cnpjgen.sh [--alpha] [--format]" >&2; exit 2 ;;
  esac
done

python3 - "$ALPHA" "$FORMAT" <<'PY'
import random, sys

alpha = sys.argv[1] == "1"
fmt = sys.argv[2] == "1"

def dv(chars, weights):
    total = sum((ord(c) - 48) * w for c, w in zip(chars, weights))
    rem = total % 11
    return "0" if rem < 2 else str(11 - rem)

digits = "0123456789"
alnum = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"

while True:
    if alpha:
        # Garante ao menos 2 letras nos 12 primeiros caracteres (IN RFB 2.229/2024)
        base = [random.choice(alnum) for _ in range(12)]
        base[2] = random.choice(letters)
        base[9] = random.choice(letters)
    else:
        base = [random.choice(digits) for _ in range(8)] + list("0001")
    if len(set(base)) == 1:
        continue
    d1 = dv(base, [5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2])
    d2 = dv(base + [d1], [6, 5, 4, 3, 2, 9, 8, 7, 6, 5, 4, 3, 2])
    cnpj = "".join(base) + d1 + d2
    if len(set(cnpj)) > 1:
        break

if fmt:
    print(f"{cnpj[:2]}.{cnpj[2:5]}.{cnpj[5:8]}/{cnpj[8:12]}-{cnpj[12:]}")
else:
    print(cnpj)
PY
