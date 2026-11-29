#!/usr/bin/env bash
# Filtra e compacta .runs/api.log por rid (X-Request-Id) ou erros, omitindo frames de framework.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

API_LOG="${E2E_API_LOG_FILE:-$RUNS_DIR/api.log}"
if [[ ! -f "$API_LOG" ]]; then
  echo "[api-log] arquivo não encontrado: $API_LOG" >&2
  exit 1
fi

python3 - "$API_LOG" "$@" <<'PY'
import argparse
import re
import sys

log_file = sys.argv[1]
parser = argparse.ArgumentParser(prog="api-log.sh")
parser.add_argument("--rid", action="append", default=[], help="Filtra por prefixo de rid= (pode repetir)")
parser.add_argument("--errors", action="store_true", help="Mostra linhas WARN/ERROR/Exception/Caused by pós-boot")
parser.add_argument("--include-boot", action="store_true", help="Com --errors, inclui também WARNs/ERRORs ocorridos durante o boot")
parser.add_argument("--last", type=int, default=40, help="Máximo de linhas exibidas (padrão: 40)")
parser.add_argument("--raw", action="store_true", help="Não colapsa frames de framework em stacktraces")
args = parser.parse_args(sys.argv[2:])

ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
TS_RE = re.compile(r"^(?:\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}|\d{2}:\d{2}:\d{2}\.\d{3})")
ERR_RE = re.compile(r"\b(?:ERROR|WARN)\b|Exception|Caused by:")
APP_FRAME_PREFIXES = ("com.tproject.", "com.tech.", "br.com.", "workshop.")

with open(log_file, "r", encoding="utf-8", errors="replace") as f:
    raw_lines = [ANSI_RE.sub("", l.rstrip("\r\n")) for l in f]

# Agrupa linhas em eventos (linha com timestamp + continuações de stacktrace)
events = []
boot_done_idx = -1
for line in raw_lines:
    if "Started " in line and "Application in " in line:
        boot_done_idx = len(events)
    if TS_RE.match(line) or not events:
        events.append([line])
    else:
        events[-1].append(line)

def collapse_stack(event_lines):
    if args.raw or len(event_lines) <= 1:
        return event_lines
    out = [event_lines[0]]
    skipped = 0
    for l in event_lines[1:]:
        stripped = l.lstrip()
        if stripped.startswith("at "):
            target = stripped[3:]
            if any(target.startswith(p) for p in APP_FRAME_PREFIXES):
                if skipped:
                    out.append(f"    ... [{skipped} frames de framework omitidos; use --raw]")
                    skipped = 0
                out.append(l)
            else:
                skipped += 1
        else:
            if skipped:
                out.append(f"    ... [{skipped} frames de framework omitidos; use --raw]")
                skipped = 0
            out.append(l)
    if skipped:
        out.append(f"    ... [{skipped} frames de framework omitidos; use --raw]")
    return out

rids = [r.lower() for r in args.rid if r]
matched = []

if rids:
    for ev in events:
        head = ev[0].lower()
        if any(f"rid={r}" in head for r in rids):
            matched.extend(collapse_stack(ev))
elif args.errors:
    def is_err(ev):
        return bool(ERR_RE.search(ev[0]))
    if args.include_boot or boot_done_idx < 0:
        target = [ev for ev in events if is_err(ev)]
    else:
        target = [ev for ev in events[boot_done_idx + 1:] if is_err(ev)]
    for ev in target:
        matched.extend(collapse_stack(ev))
else:
    for ev in events[-max(1, args.last):]:
        matched.extend(collapse_stack(ev))

if not matched:
    print("[api-log] nenhuma linha encontrada para o filtro informado.")
    sys.exit(0)

if args.last > 0 and len(matched) > args.last:
    omitted = len(matched) - args.last
    print(f"[api-log] ... [{omitted} linhas anteriores omitidas; use --last N]")
    matched = matched[-args.last:]

for l in matched:
    print(l)
PY
