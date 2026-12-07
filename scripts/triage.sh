#!/usr/bin/env bash
# Triagem pós-falha em 1 chamada (~20-40 linhas): Maestro FAILED + HTTP >=400 + api.log por rid=
# + dicas determinísticas (seção 4) quando o Maestro aponta foco/texto ou seletor ausente.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MAESTRO_OUT="$RUNS_DIR/maestro-out"
TRACE_FILE="$RUNS_DIR/proxy-trace.jsonl"
API_LOG="$RUNS_DIR/api.log"
LAST_RUN_TS_FILE="$RUNS_DIR/last-run.ts"

python3 - "$MAESTRO_OUT" "$TRACE_FILE" "$API_LOG" "$SCRIPT_DIR/api-log.sh" "$LAST_RUN_TS_FILE" "$@" <<'PY'
import argparse
import json
import pathlib
import subprocess
import sys

maestro_out = pathlib.Path(sys.argv[1])
trace_file = pathlib.Path(sys.argv[2])
api_log = pathlib.Path(sys.argv[3])
api_log_sh = sys.argv[4]
last_run_ts_file = pathlib.Path(sys.argv[5])

parser = argparse.ArgumentParser(prog="triage.sh")
parser.add_argument("--last", type=int, default=5, help="Máximo de requisições HTTP exibidas (padrão: 5)")
parser.add_argument("--all-trace", action="store_true", help="Inclui requisições anteriores à última execução de run-flow.sh")
args = parser.parse_args(sys.argv[6:])

since_ts = ""
if not args.all_trace and last_run_ts_file.exists():
    since_ts = last_run_ts_file.read_text(encoding="utf-8", errors="replace").strip()

def trunc(val, limit):
    s = json.dumps(val, ensure_ascii=False) if not isinstance(val, str) else val
    return s if len(s) <= limit else f"{s[:limit]}... [+{len(s)-limit} chars]"

def describe_cmd(cmd_dict):
    if not isinstance(cmd_dict, dict) or not cmd_dict:
        return "unknown"
    k = next(iter(cmd_dict.keys()))
    v = cmd_dict[k]
    if isinstance(v, dict):
        # Extrai campos úteis sem despejar árvores inteiras
        parts = []
        for field in ("selector", "text", "url", "path", "condition"):
            if field in v and v[field] is not None:
                parts.append(f"{field}={trunc(v[field], 120)}")
        if parts:
            return f"{k}({', '.join(parts)})"
    return k

print("=== 1. MAESTRO (última execução) ===")
if maestro_out.exists():
    run_dirs = sorted([p for p in maestro_out.iterdir() if p.is_dir()], key=lambda p: p.stat().st_mtime)
else:
    run_dirs = []

# Sinais usados pela seção 4 (dicas determinísticas). Só são preenchidos a partir do
# que o Maestro registrou em commands.json — nada de heurística sobre rede/log.
focus_hit = None    # (flow, seq, desc) — entrada de texto/foco
selector_hit = None # (flow, seq, msg) — seletor/elemento não encontrado
FOCUS_ERRORS = ("not focused", "no focus", "lost focus", "focus error", "unable to type")
SELECTOR_ERRORS = ("element not found", "unable to find", "not visible")


def first_key(obj):
    return next(iter(obj.keys()), "") if isinstance(obj, dict) else ""

if not run_dirs:
    print("[maestro] nenhuma execução encontrada em .runs/maestro-out/")
else:
    latest = run_dirs[-1]
    cmd_files = sorted(latest.rglob("commands.json"))
    if not cmd_files:
        print(f"[maestro] sem commands.json em {latest.name}")
    for cf in cmd_files:
        flow_dir = cf.parent
        flow_name = flow_dir.name
        try:
            cmds = json.loads(cf.read_text(encoding="utf-8", errors="replace"))
        except Exception as exc:
            print(f"[maestro] {flow_name}: erro ao ler commands.json ({exc})")
            continue
        failed = [c for c in cmds if isinstance(c, dict) and c.get("metadata", {}).get("status") == "FAILED"]
        if not failed:
            print(f"[PASS] {flow_name} ({len(cmds)} comandos) [{latest.name}]")
        else:
            print(f"[FAIL] {flow_name} ({len(failed)} comando(s) falharam) [{latest.name}]")
            for c in failed[:3]:
                meta = c.get("metadata", {})
                seq = meta.get("sequenceNumber", "?")
                desc = describe_cmd(c.get("command", {}))
                err = meta.get("error") or {}
                msg = err.get("message") if isinstance(err, dict) else str(err)
                print(f"  seq={seq} {desc}")
                if msg:
                    print(f"    erro: {trunc(msg, 300)}")

            # Seção 4: sinais por comando falhado (o primeiro de cada tipo é o que a dica cita).
            for idx, c in enumerate(cmds):
                if not isinstance(c, dict) or c.get("metadata", {}).get("status") != "FAILED":
                    continue
                meta = c.get("metadata", {})
                seq = meta.get("sequenceNumber", "?")
                cmd_name = first_key(c.get("command", {}))
                cmd_desc = describe_cmd(c.get("command", {}))
                err = meta.get("error") or {}
                msg = err.get("message") if isinstance(err, dict) else str(err)
                text = f"{cmd_name} {msg or ''}".lower()
                prev_name = first_key(cmds[idx - 1].get("command", {})) if idx > 0 and isinstance(cmds[idx - 1], dict) else ""

                # Regra A: digitação/foco — o comando é inputText, o erro fala de foco, ou a
                # falha vem imediatamente depois de um inputText no mesmo flow.
                if focus_hit is None and (
                    "inputtext" in cmd_name.lower()
                    or "inputtext" in prev_name.lower()
                    or any(k in text for k in FOCUS_ERRORS)
                ):
                    reason = "falha em/após inputText" if "inputtext" in f"{cmd_name}{prev_name}".lower() else "erro de foco"
                    focus_hit = (flow_name, seq, f"{cmd_desc} ({reason})")

                # Regra B: seletor/elemento não encontrado nas mensagens do Maestro.
                if selector_hit is None and any(k in (msg or "").lower() for k in SELECTOR_ERRORS):
                    selector_hit = (flow_name, seq, trunc(msg, 200))

            hier = flow_dir / "screen-hierarchy"
            if hier.exists() and any(hier.iterdir()):
                print(f"  hierarchy: {hier}")

print("\n=== 2. REDE HTTP (proxy-trace.jsonl) ===")
error_rids = []
has_synthetic_http_errors = False
if not trace_file.exists():
    print("[trace] proxy-trace.jsonl não encontrado.")
else:
    non_opt = []
    errors = []
    with trace_file.open("r", encoding="utf-8", errors="replace") as f:
        for idx, line in enumerate(f, start=1):
            line = line.strip()
            if not line:
                continue
            try:
                o = json.loads(line)
            except json.JSONDecodeError:
                continue
            if since_ts and o.get("ts", "") < since_ts:
                continue
            if o.get("method") == "OPTIONS":
                continue
            o["_idx"] = idx
            rid = ""
            for side in ("response", "request"):
                for hk, hv in o.get(side, {}).get("headers", {}).items():
                    if hk.lower() == "x-request-id" and hv:
                        rid = str(hv)
                        break
                if rid:
                    break
            o["_rid"] = rid
            non_opt.append(o)
            if int(o.get("status", 0)) >= 400:
                errors.append(o)

    if errors:
        shown = errors[-args.last:]
        scope = f" desde {since_ts}" if since_ts else ""
        print(f"[erros HTTP{scope}: {len(errors)} encontrado(s), exibindo últimos {len(shown)}]")
        for e in shown:
            q = f"?{e['query']}" if e.get("query") else ""
            rid_short = e["_rid"][:8] if e["_rid"] else ""
            rid_part = f" rid={rid_short}" if rid_short else ""
            if rid_short and rid_short not in error_rids:
                error_rids.append(rid_short)
            elif not rid_short and e.get("mode", "pass") != "pass":
                has_synthetic_http_errors = True
            print(f"  [#{e['_idx']}] {e['method']} {e['path']}{q} -> {e['status']} ({e['duration_ms']}ms) mode={e['mode']}{rid_part}")
            if e["request"].get("body") is not None:
                print(f"    req.body : {trunc(e['request']['body'], 300)}")
            if e["response"].get("body") is not None:
                print(f"    resp.body: {trunc(e['response']['body'], 600)}")
    elif non_opt:
        shown = non_opt[-args.last:]
        scope = f" desde {since_ts}" if since_ts else ""
        print(f"[0 erros HTTP{scope}; últimas {len(shown)} requisições]")
        for e in shown:
            q = f"?{e['query']}" if e.get("query") else ""
            rid_part = f" rid={e['_rid'][:8]}" if e["_rid"] else ""
            print(f"  [#{e['_idx']}] {e['method']} {e['path']}{q} -> {e['status']} ({e['duration_ms']}ms) mode={e['mode']}{rid_part}")
    else:
        note = f" desde {since_ts} (use --all-trace para ver anteriores)" if since_ts else ""
        print(f"[trace] nenhuma requisição registrada{note}.")

print("\n=== 3. API LOG (.runs/api.log) ===")
if not api_log.exists():
    print("[api-log] api.log não encontrado.")
else:
    if error_rids:
        cmd = ["bash", api_log_sh, "--last", "30"]
        for r in error_rids:
            cmd.extend(["--rid", r])
        print(f"[filtrado por rid={','.join(error_rids)}]")
        res = subprocess.run(cmd, capture_output=True, text=True)
        print(res.stdout.rstrip() or "[api-log] sem linhas para esses rids.")
    elif has_synthetic_http_errors:
        print("[api-log] erros HTTP sintéticos do proxy (sem rid=); rode api-log.sh --errors se quiser inspecionar o log da API.")
    else:
        res = subprocess.run(["bash", api_log_sh, "--errors", "--last", "20"], capture_output=True, text=True)
        print(res.stdout.rstrip() or "[api-log] nenhum WARN/ERROR pós-boot.")

# --- 4. Dicas determinísticas -----------------------------------------------------
# Emitido só quando algum sinal de fato casou: sem match, nenhuma seção (sem ruído).
TIPS = []
if focus_hit:
    flow, seq, detail = focus_hit
    TIPS.append(
        f"[foco/texto] {flow} seq={seq}: {detail}\n"
        "  Rode o mesmo flow com o pointer move fixo para isolar se é regressão de foco do modo\n"
        "  seletivo (default do fork):\n"
        f"    MAESTRO_WEB_POINTER_MOVE_MODE=fixed bash e2e-maestro/scripts/run-flow.sh <flow de {flow}>\n"
        "  Se passar em fixed, o problema está no patch seletivo (selective) do Maestro, não no app."
    )
if selector_hit:
    flow, seq, msg = selector_hit
    TIPS.append(
        f"[seletor] {flow} seq={seq}: {msg}\n"
        "  Confira o Semantics(identifier:) do widget e o id usado no flow:\n"
        "    bash e2e-maestro/scripts/semantics-index.sh\n"
        "    (equivalente manual: grep -rn 'semanticsIdentifier' no lib/ do flutter-workshop-front)\n"
        "  Se o run gerou screen-hierarchy, a árvore do que estava na tela está em\n"
        f"  {maestro_out}/<run>/{flow}/screen-hierarchy."
    )

if TIPS:
    print("\n=== 4. DICAS DETERMINÍSTICAS ===")
    for tip in TIPS:
        print(tip)
PY
