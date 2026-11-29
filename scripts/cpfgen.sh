#!/usr/bin/env bash
# Gera CPFs sintéticos com dígitos verificadores válidos (módulo 11) para testes E2E.
# Uso: cpfgen.sh [--count N] [--seed N] [--formatted]
set -euo pipefail

python3 - "$@" <<'PY'
import argparse
import random
import sys

parser = argparse.ArgumentParser(prog="cpfgen.sh")
parser.add_argument("--count", "-n", type=int, default=1, help="Quantidade de CPFs (padrão: 1)")
parser.add_argument("--seed", type=int, default=None, help="Seed determinística opcional")
parser.add_argument("--formatted", "-f", action="store_true", help="Formata como 000.000.000-00")
args = parser.parse_args(sys.argv[1:])

rng = random.Random(args.seed) if args.seed is not None else random.SystemRandom()

def calc_dv(digits):
    weight = len(digits) + 1
    total = sum(d * (weight - i) for i, d in enumerate(digits))
    rem = (total * 10) % 11
    return 0 if rem == 10 else rem

def gen_one():
    while True:
        base = [rng.randint(0, 9) for _ in range(9)]
        if len(set(base)) > 1:
            break
    d1 = calc_dv(base)
    d2 = calc_dv(base + [d1])
    raw = "".join(str(x) for x in base + [d1, d2])
    if args.formatted:
        return f"{raw[:3]}.{raw[3:6]}.{raw[6:9]}-{raw[9:]}"
    return raw

seen = set()
while len(seen) < max(1, args.count):
    cpf = gen_one()
    if cpf not in seen:
        seen.add(cpf)
        print(cpf)
PY
