#!/usr/bin/env bash
# Inspeciona o trace HTTP gravado pelo proxy (.runs/proxy-trace.jsonl) estilo aba Network.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

TRACE_FILE="$RUNS_DIR/proxy-trace.jsonl"

if [[ "${1:-}" == "--clear" ]]; then
  : > "$TRACE_FILE"
  echo "[trace] limpo: $TRACE_FILE"
  exit 0
fi

if [[ ! -f "$TRACE_FILE" ]]; then
  echo "[trace] arquivo ainda não existe: $TRACE_FILE (suba o proxy com proxy-start.sh)" >&2
  exit 1
fi

python3 - "$TRACE_FILE" "$@" <<'PY'
import argparse
import json
import sys

trace_file = sys.argv[1]
parser = argparse.ArgumentParser(prog="trace.sh")
parser.add_argument("--last", type=int, default=20, help="Número máximo de requisições exibidas (padrão: 20)")
parser.add_argument("--errors", action="store_true", help="Mostra apenas status >= 400 (ativa --body)")
parser.add_argument("--path", default="", help="Filtra por substring no path")
parser.add_argument("--method", default="", help="Filtra por método HTTP (GET, POST, ...)")
parser.add_argument("--rid", default="", help="Filtra por prefixo de X-Request-Id")
parser.add_argument("--body", action="store_true", help="Exibe request/response bodies (truncados em 600 chars)")
parser.add_argument("--full-body", action="store_true", help="Exibe bodies completos (até 8 KB do proxy)")
parser.add_argument("--headers", action="store_true", help="Exibe headers relevantes (omite boilerplate CORS/security)")
parser.add_argument("--all-headers", action="store_true", help="Exibe todos os headers sem filtro")
parser.add_argument("--include-options", action="store_true", help="Inclui preflight OPTIONS")
parser.add_argument("--json", action="store_true", help="Saída JSON bruta")
args = parser.parse_args(sys.argv[2:])

if args.errors:
    args.body = True
if args.full_body:
    args.body = True
if args.all_headers:
    args.headers = True

BODY_PREVIEW_LIMIT = 600
BOILERPLATE_HEADERS = {
    "vary", "x-content-type-options", "x-xss-protection", "cache-control",
    "pragma", "expires", "x-frame-options", "date", "connection", "keep-alive",
    "transfer-encoding", "content-length", "server", "host", "accept-encoding",
    "user-agent", "referer", "origin", "accept", "accept-language",
}

def get_rid(entry):
    for side in ("response", "request"):
        hdrs = entry.get(side, {}).get("headers", {})
        for k, v in hdrs.items():
            if k.lower() == "x-request-id" and v:
                return str(v)
    return ""

def filter_headers(hdrs):
    if args.all_headers:
        return hdrs, 0
    kept = {}
    omitted = 0
    for k, v in hdrs.items():
        kl = k.lower()
        if kl in BOILERPLATE_HEADERS or kl.startswith("access-control-") or kl.startswith("sec-"):
            omitted += 1
        else:
            kept[k] = v
    return kept, omitted

def fmt_body(val):
    s = json.dumps(val, ensure_ascii=False) if not isinstance(val, str) else val
    if not args.full_body and len(s) > BODY_PREVIEW_LIMIT:
        extra = len(s) - BODY_PREVIEW_LIMIT
        return f"{s[:BODY_PREVIEW_LIMIT]}... [+{extra} chars; use --full-body]"
    return s

entries = []
with open(trace_file, "r", encoding="utf-8") as f:
    for idx, line in enumerate(f, start=1):
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        obj["_idx"] = idx
        rid = get_rid(obj)
        obj["_rid"] = rid
        if not args.include_options and obj.get("method") == "OPTIONS":
            continue
        if args.errors and int(obj.get("status", 0)) < 400:
            continue
        if args.path and args.path not in obj.get("path", ""):
            continue
        if args.method and obj.get("method", "").upper() != args.method.upper():
            continue
        if args.rid and not rid.lower().startswith(args.rid.lower()):
            continue
        entries.append(obj)

entries = entries[-args.last:] if args.last > 0 else entries

if not entries:
    print("[trace] nenhuma requisição encontrada para o filtro informado.")
    sys.exit(0)

if args.json:
    for e in entries:
        e.pop("_idx", None)
        e.pop("_rid", None)
        print(json.dumps(e, ensure_ascii=False))
    sys.exit(0)

for e in entries:
    q = f"?{e['query']}" if e.get("query") else ""
    rid_part = f" rid={e['_rid'][:8]}" if e.get("_rid") else ""
    print(
        f"[#{e['_idx']}] {e['ts']} {e['method']} {e['path']}{q} -> "
        f"{e['status']} ({e['duration_ms']}ms) mode={e['mode']}{rid_part}"
    )
    if args.headers:
        req_h, req_om = filter_headers(e["request"]["headers"])
        resp_h, resp_om = filter_headers(e["response"]["headers"])
        req_note = f" (+{req_om} omitidos; --all-headers)" if req_om else ""
        resp_note = f" (+{resp_om} omitidos; --all-headers)" if resp_om else ""
        print(f"  req.headers{req_note} :", json.dumps(req_h, ensure_ascii=False))
        print(f"  resp.headers{resp_note}:", json.dumps(resp_h, ensure_ascii=False))
    if args.body:
        req_b = e["request"]["body"]
        resp_b = e["response"]["body"]
        if req_b is not None:
            trunc = " [TRUNCATED]" if e["request"].get("body_truncated") else ""
            print(f"  req.body{trunc}:", fmt_body(req_b))
        if resp_b is not None:
            trunc = " [TRUNCATED]" if e["response"].get("body_truncated") else ""
            print(f"  resp.body{trunc}:", fmt_body(resp_b))
PY
