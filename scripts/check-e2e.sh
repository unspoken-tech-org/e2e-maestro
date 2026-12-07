#!/usr/bin/env bash
set -euo pipefail

# Static guardrails for e2e-maestro scripts, scenarios, and flows.
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fail=0
FLOWS_DIR="$E2E_ROOT/flows"
ALLOWLIST="$E2E_ROOT/scripts/lint-allowlist.tsv"
SUITE_SCRIPT="$E2E_ROOT/scripts/run-suite.sh"
LINT_ONLY=0
ORPHANS_ONLY=0

usage() {
  cat <<'USAGE'
Uso: check-e2e.sh [--lint-only] [--orphans-only] [--flows-dir DIR] [--allowlist FILE]
                   [--suite-script FILE]

  --lint-only        roda apenas o lint de flows (checks 4d) — usado por test-check-e2e.sh
  --orphans-only     roda apenas o guardrail de flows órfãos (check 4l) — usado por test-check-e2e.sh
  --flows-dir DIR    diretório de flows a lintar/auditar (padrão: <repo>/flows)
  --allowlist FILE   allowlist legada do lint (padrão: <repo>/scripts/lint-allowlist.tsv)
  --suite-script FILE  run-suite.sh que registra os flows (padrão: <repo>/scripts/run-suite.sh)
USAGE
}

while (( $# )); do
  case "$1" in
    --lint-only) LINT_ONLY=1; shift ;;
    --orphans-only) ORPHANS_ONLY=1; shift ;;
    --flows-dir) FLOWS_DIR="${2:?--flows-dir exige um diretório}"; shift 2 ;;
    --allowlist) ALLOWLIST="${2:?--allowlist exige um arquivo}"; shift 2 ;;
    --suite-script) SUITE_SCRIPT="${2:?--suite-script exige um arquivo}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "check-e2e.sh: argumento desconhecido: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Lint determinístico contra flows Maestro lentos/não otimizados (checks 4d). Roda também
# isolado (--lint-only) sobre diretórios sintéticos em scripts/test-check-e2e.sh.
run_flow_lint() {
  python3 - "$FLOWS_DIR" "$ALLOWLIST" <<'PY'
import collections, datetime, glob, os, re, sys

flows_dir, allowlist_path = sys.argv[1], sys.argv[2]

# Teto de comandos por flow (1 flow = 1 jornada). Allowlist legada cobre os flows da Etapa 5.
MAX_CMDS = 50
# Teto de timeout de extendedWaitUntil: o flow deve reagir à condição real da UI, não esperar
# pelo pior caso. Só boot/fault/auth podem esperar até 30 s (cold start do Flutter Web).
DEFAULT_CAP_MS = 15000
CAP_MS = 30000
CAP_EXCEPTIONS = {
    "subflows/boot_home.yaml",
    "faults/sad_proxy_502_boot.yaml",
    "auth/sad_auth_setup.yaml",
}
# Widgets nativos do Material (date picker): não expõem Semantics id; o rótulo é estável.
NATIVE_TAP_LABELS = {
    "OK",
    "Cancelar",
    "Próximo mês",
    "Mudar para modo de entrada",
    "Salvar data",
    "${PICK_VALID_LABEL}",
}
RETRY_EXCEPTIONS = {"subflows/open_customer_detail.yaml", "subflows/nav_customer_detail.yaml"}
RELOAD_PREFIX = "# PERSISTENCE_RELOAD:"
BUSINESS_RULE_PREFIX = "# BUSINESS_RULE:"
FAIL_RULES = {"wait-animation", "extended-timeout", "reload-multi", "tap-on-no-id",
              "flow-size", "retry-block", "blind-scroll"}
WARN_RULES = {"assert-not-visible", "assert-visible-cascade"}

CMD = re.compile(r"^(\s*)-\s")


def norm_selector(text):
    """Normaliza o seletor textual: sem aspas externas e sem espaços nas pontas."""
    s = text.strip()
    if len(s) >= 2 and s[0] == s[-1] and s[0] in "\"'":
        s = s[1:-1]
    return s.strip()


flows = sorted(glob.glob(os.path.join(flows_dir, "**", "*.yaml"), recursive=True))
flows = [f for f in flows if os.path.basename(f) != "config.yaml"]
if not flows:
    print("FAIL: lint de flows: nenhum flow YAML encontrado em " + flows_dir)
    sys.exit(1)

violations = []
warns = collections.defaultdict(list)
boot_cache = {}


def count_boots(path, seen=()):
    """Recargas do app que o flow realmente executa: launchApp + subflows incluídos.

    Resolve `runFlow`/`file:` transitivamente porque `nav_*.yaml` navega sem relançar e
    `open_*.yaml`/`boot_home.yaml` relançam — contar a inclusão crua daria falso positivo
    no par canônico `boot_home` + `open_customers`.
    """
    key = os.path.normpath(path)
    if key in boot_cache:
        return boot_cache[key]
    if not os.path.isfile(key) or key in seen:
        return 0
    seen = seen + (key,)
    total = 0
    for line in open(key, encoding="utf-8").read().splitlines():
        if re.match(r"^\s*-\s*launchApp\b", line):
            total += 1
            continue
        m = re.match(r"^\s*-\s*runFlow\s*:\s*(\S+)\s*$", line) or re.search(r"file:\s*([^\s#]+)", line)
        if m:
            inc = os.path.normpath(os.path.join(os.path.dirname(key), norm_selector(m.group(1))))
            total += count_boots(inc, seen)
    boot_cache[key] = total
    return total


def add(rule, flow, match, line, detail):
    violations.append({"rule": rule, "flow": flow, "match": match, "line": line, "detail": detail})


for path in flows:
    flow = os.path.relpath(path, flows_dir).replace("\\", "/")
    lines = open(path, encoding="utf-8").read().splitlines()

    # Comandos de topo: `- cmd` no menor recuo do arquivo. Blocos aninhados (retry/commands)
    # não contam para o orçamento nem para as regras por comando.
    indents = [len(m.group(1)) for m in (CMD.match(l) for l in lines) if m]
    base_indent = min(indents) if indents else 0
    top = [(i, l) for i, l in enumerate(lines) if CMD.match(l) and len(CMD.match(l).group(1)) == base_indent]

    def block_end(i):
        j = i + 1
        while j < len(lines) and not CMD.match(lines[j]):
            j += 1
        return j

    # Regra 2: waitForAnimationToEnd esconde a condição real da UI (espera fixa ~3 s).
    for i, l in top:
        if re.match(r"^\s*-\s*waitForAnimationToEnd\b", l):
            add("wait-animation", flow, "waitForAnimationToEnd", i + 1,
                "waitForAnimationToEnd (use extendedWaitUntil na condição real da UI)")

    # Regra 3: teto de timeout do extendedWaitUntil.
    cap = CAP_MS if flow in CAP_EXCEPTIONS else DEFAULT_CAP_MS
    for i, l in top:
        if not re.match(r"^\s*-\s*extendedWaitUntil\b", l):
            continue
        for j in range(i + 1, block_end(i)):
            m = re.search(r"timeout:\s*(\d+)", lines[j])
            if m and int(m.group(1)) > cap:
                ms = int(m.group(1))
                add("extended-timeout", flow, "timeout:%d" % ms, j + 1,
                    "extendedWaitUntil timeout: %d > teto %d ms" % (ms, cap))

    # Regra 4: >=2 recargas do app no mesmo flow, salvo '# PERSISTENCE_RELOAD: <motivo>'.
    boots = 0
    for i, l in top:
        gained, target = 0, None
        if re.match(r"^\s*-\s*launchApp\b", l):
            gained, target = 1, "launchApp"
        elif re.match(r"^\s*-\s*runFlow\b", l):
            candidates = []
            inline = re.match(r"^\s*-\s*runFlow\s*:\s*(\S.*)$", l)
            if inline:
                candidates.append(norm_selector(inline.group(1)))
            for j in range(i + 1, block_end(i)):
                m = re.search(r"file:\s*([^\s#]+)", lines[j])
                if m:
                    candidates.append(norm_selector(m.group(1)))
                    break
            for cand in candidates:
                resolved = os.path.normpath(os.path.join(os.path.dirname(path), cand))
                gained = count_boots(resolved)
                if gained:
                    target = os.path.relpath(resolved, flows_dir).replace("\\", "/")
                    break
        if not gained:
            continue
        boots += gained
        if boots < 2:
            continue
        if i > 0 and lines[i - 1].strip().startswith(RELOAD_PREFIX):
            continue
        add("reload-multi", flow, "reload:" + target, i + 1,
            "%d recargas do app no mesmo flow (subflow incluso): adicione '%s <motivo>' na linha anterior"
            % (boots, RELOAD_PREFIX))

    # Regra 5: tapOn sem id (texto frágil), salvo rótulo estável de widget nativo do Material.
    for i, l in top:
        inline = re.match(r"^\s*-\s*tapOn\s*:\s*(\S.*)$", l)
        if inline:
            sel = norm_selector(inline.group(1))
        elif re.match(r"^\s*-\s*tapOn\s*:\s*$", l):
            body = lines[i + 1:block_end(i)]
            if any(re.match(r"^\s*id:", b) for b in body):
                continue
            sel, depth = None, None
            for b in body:
                mm = re.match(r"^(\s*)(\w+):\s*(.*)$", b)
                if not mm:
                    continue
                if depth is None:
                    depth = len(mm.group(1))
                if len(mm.group(1)) == depth and mm.group(2) == "text":
                    sel = norm_selector(mm.group(3))
                    break
            if sel is None:
                sel = "<sem id/text>"
        else:
            continue
        if sel in NATIVE_TAP_LABELS:
            continue
        add("tap-on-no-id", flow, "tapOn:" + sel, i + 1, 'tapOn sem id: "%s"' % sel)

    # Regra 6 (WARN): >2 assertNotVisible no mesmo flow, salvo '# BUSINESS_RULE: <motivo>'.
    n_not_visible = sum(1 for i, l in top if re.match(r"^\s*-\s*assertNotVisible\b", l))
    if n_not_visible > 2 and not any(l.strip().startswith(BUSINESS_RULE_PREFIX) for l in lines):
        warns["assert-not-visible"].append("%s(%d)" % (flow, n_not_visible))

    # Regra 7: orçamento de comandos.
    if len(top) > MAX_CMDS:
        add("flow-size", flow, "size", 1,
            "%d comandos > teto %d (1 flow = 1 jornada)" % (len(top), MAX_CMDS))

    # Regra 8: blocos retry: novos (mascaram a condição em vez de corrigi-la).
    if flow not in RETRY_EXCEPTIONS:
        for i, l in top:
            if re.match(r"^\s*-\s*retry\b", l):
                add("retry-block", flow, "retry", i + 1,
                    "retry: esconde instabilidade: corrija a espera/extendedWaitUntil")

    # Regra 9 (WARN): cascata de 4+ assertVisible sem ação intermediária.
    run = 0
    for i, l in top:
        run = run + 1 if re.match(r"^\s*-\s*assertVisible\b", l) else 0
        if run == 4:
            warns["assert-visible-cascade"].append(flow)
            break

    # Regra 10: scroll/swipe cego (use scrollUntilVisible com a condição alvo).
    for i, l in top:
        m = re.match(r"^\s*-\s*(scroll|swipe)\b", l)
        if m:
            add("blind-scroll", flow, m.group(1), i + 1,
                "%s cego: use scrollUntilVisible com a condição alvo" % m.group(1))

# ---- allowlist legada ----
header = ["rule", "flow", "match", "motivo", "WORKS-id", "expira"]
allow_errors = 0
if not os.path.exists(allowlist_path):
    print("FAIL: allowlist ausente: " + allowlist_path)
    sys.exit(1)
raw = open(allowlist_path, encoding="utf-8").read().splitlines()
if not raw or raw[0].split("\t") != header:
    print("FAIL: " + os.path.basename(allowlist_path) + ": cabeçalho deve ser " + "\\t".join(header))
    sys.exit(1)

flow_set = {os.path.relpath(p, flows_dir).replace("\\", "/") for p in flows}
today = datetime.date.today()
allowed = collections.Counter()

for n, line in enumerate(raw[1:], start=2):
    if not line.strip() or line.startswith("#"):
        continue
    cols = line.split("\t")
    if len(cols) != 6:
        print("FAIL: allowlist:%d: esperadas 6 colunas separadas por TAB, achei %d" % (n, len(cols)))
        allow_errors += 1
        continue
    rule, flow, match, motivo, works, expira = (c.strip() for c in cols)
    problems = []
    if rule in WARN_RULES:
        problems.append("'%s' é WARN e não entra na allowlist" % rule)
    elif rule not in FAIL_RULES:
        problems.append("regra desconhecida '%s'" % rule)
    if flow not in flow_set:
        problems.append("flow inexistente '%s'" % flow)
    if not motivo:
        problems.append("motivo vazio")
    if not re.fullmatch(r"WORKS-\d+", works):
        problems.append("WORKS-id ausente/inválido '%s'" % works)
    try:
        exp = datetime.date.fromisoformat(expira)
    except ValueError:
        problems.append("expira inválida '%s' (YYYY-MM-DD)" % expira)
    if problems:
        print("FAIL: allowlist:%d: %s" % (n, "; ".join(problems)))
        allow_errors += 1
        continue
    if exp < today:
        print("FAIL: allowlist:%d: entrada vencida em %s ('%s'): reduza o flow ou renove com motivo"
              % (n, expira, flow))
        allow_errors += 1
        continue
    allowed[(rule, flow, match)] += 1

# Cada linha tolera exatamente UMA violação idêntica: um caso novo na mesma regra/flow falha.
fails = allow_errors
tolerated = 0
for v in violations:
    key = (v["rule"], v["flow"], v["match"])
    if allowed[key] > 0:
        allowed[key] -= 1
        tolerated += 1
        continue
    fails += 1
    print("FAIL: %s: flows/%s:%d %s" % (v["rule"], v["flow"], v["line"], v["detail"]))

for (rule, flow, match), n in sorted(allowed.items()):
    if n > 0:
        fails += n
        print("FAIL: allowlist: entrada obsoleta (%s, %s, %s): a violação sumiu, remova a linha"
              % (rule, flow, match))

for rule, items in sorted(warns.items()):
    pretty = [i if i.startswith("flows/") else "flows/" + i for i in items]
    print("WARN: %s: %d flow(s) legado(s): %s" % (rule, len(pretty), ", ".join(pretty)))

if fails:
    print("lint de flows: %d falha(s) em %d flow(s)" % (fails, len(flows)))
    sys.exit(1)

print("OK: lint de flows: %d flow(s), %d violação(ões) tolerada(s) pela allowlist legada, 0 pendente(s)"
      % (len(flows), tolerated))
PY
}

# Guardrail de flows órfãos (check 4l): todo `*.yaml` sob $FLOWS_DIR precisa estar
# registrado em scripts/run-suite.sh, nos arrays `*_FLOWS=(...)` ou nas chamadas
# `run_fault ... "faults/<arquivo>.yaml"`. Sem isso um flow novo passa a existir no
# repositório sem nunca rodar na suíte (dívida silenciosa). Exceções explícitas abaixo.
run_orphan_flows_check() {
  python3 - "$FLOWS_DIR" "$SUITE_SCRIPT" <<'PY'
import glob, os, re, sys

flows_dir, suite_script = sys.argv[1], sys.argv[2]

# Não são órfãos por definição (documentados aqui, não no run-suite.sh):
#   - config.yaml      configuração global do Maestro, não é flow;
#   - subflows/**      bibliotecas de passos, incluídas por outros flows via runFlow;
#   - auth/**          setup de autenticação (ex.: auth/sad_auth_setup.yaml roda isolado
#                      com `web-start.sh --no-dev-key`);
#   - STANDALONE_FLOWS legados que rodam avulsos de propósito.
FILE_EXCEPTIONS = {"config.yaml"}
DIR_EXCEPTIONS = ("auth/", "subflows/")

# Smokes onda2_* ficam fora do `base` e continuam no config.yaml para rodar avulsos
# (ver o cabeçalho de scripts/run-suite.sh): legado consciente, não órfão.
STANDALONE_FLOWS = {
    "onda2_customer_devices_and_duplicates.yaml",
    "onda2_home_dashboard.yaml",
    "onda2_new_service_order.yaml",
    "onda2_order_details_decision13.yaml",
    "onda2_orders_list_search.yaml",
}

# `smoke_customers.yaml` já está em BASE_FLOWS e os `faults/*.yaml` já são passados ao
# run_fault: NÃO entram aqui. Um fault novo sem `run_fault` correspondente é órfão.

if not os.path.isdir(flows_dir):
    print("FAIL: guardrail de flows órfãos: diretório ausente: " + flows_dir)
    sys.exit(1)
if not os.path.isfile(suite_script):
    print("FAIL: guardrail de flows órfãos: script da suíte ausente: " + suite_script)
    sys.exit(1)

# Referências: qualquer token `*.yaml` fora de comentário (arrays *_FLOWS, run_fault,
# SMOKE_BATCHES ...). Comentários (`# ...`) não registram flow nenhum.
registered = set()
for raw in open(suite_script, encoding="utf-8").read().splitlines():
    line = raw.split("#", 1)[0]
    if not line.strip():
        continue
    for tok in re.findall(r"[A-Za-z0-9_./-]+\.yaml", line):
        registered.add(os.path.normpath(tok).replace("\\", "/"))

flows = sorted(glob.glob(os.path.join(flows_dir, "**", "*.yaml"), recursive=True))
if not flows:
    print("FAIL: guardrail de flows órfãos: nenhum flow YAML encontrado em " + flows_dir)
    sys.exit(1)

orphans = []
for path in flows:
    rel = os.path.relpath(path, flows_dir).replace("\\", "/")
    if os.path.basename(rel) in FILE_EXCEPTIONS:
        continue
    if any(rel.startswith(d) for d in DIR_EXCEPTIONS):
        continue
    if rel in STANDALONE_FLOWS:
        continue
    if rel in registered:
        continue
    orphans.append(rel)

if orphans:
    print("FAIL: guardrail de flows órfãos: %d flow(s) em %s sem registro em %s:"
          % (len(orphans), os.path.join(flows_dir, "").rstrip(os.sep), os.path.basename(suite_script)))
    for rel in orphans:
        print("  - flows/" + rel)
    print("Como corrigir: registre cada flow acima em um grupo de scripts/run-suite.sh")
    print("  (adicione-o ao array *_FLOWS=(...) do lote/cenário certo ou crie a chamada")
    print('  `run_fault ... "faults/<arquivo>.yaml"` para um flow de fault).')
    print("Se o flow roda avulso/legado de propósito, justifique-o em STANDALONE_FLOWS neste check.")
    sys.exit(1)

print("OK: guardrail de flows órfãos: %d flow(s) auditado(s), todos registrados em %s"
      " (ou exceções explícitas)" % (len(flows), os.path.basename(suite_script)))
PY
}

if (( ORPHANS_ONLY != 0 )); then
  run_orphan_flows_check
  exit 0
fi

if (( LINT_ONLY != 0 )); then
  run_flow_lint
  exit 0
fi

echo "1) Checking shell syntax (bash -n)..."
while IFS= read -r -d '' sh_file; do
  if ! bash -n "$sh_file"; then
    echo "FAIL: syntax error in $sh_file"
    fail=1
  fi
done < <(find "$E2E_ROOT/scripts" -maxdepth 3 -name "*.sh" -print0)

echo "2) Checking scenario scripts (db/scenarios) do not hardcode API port 8085..."
if [[ ! -d "$E2E_ROOT/db/scenarios" ]]; then
  echo "FAIL: diretório de cenários ausente: $E2E_ROOT/db/scenarios (atualize o caminho do check)"
  fail=1
elif grep -rnE '127\.0\.0\.1:8085|localhost:8085' "$E2E_ROOT/db/scenarios/"; then
  echo "FAIL: scenario scripts must use \${E2E_API_PORT}, not hardcoded 8085"
  fail=1
fi

echo "3) Checking .env, .runs/, and .evidence/ are not tracked in git..."
if git -C "$E2E_ROOT" ls-files --error-unmatch .env >/dev/null 2>&1; then
  echo "FAIL: .env is tracked in git"
  fail=1
fi
if [[ -n "$(git -C "$E2E_ROOT" ls-files .runs)" ]]; then
  echo "FAIL: .runs/ files are tracked in git"
  fail=1
fi
if [[ -n "$(git -C "$E2E_ROOT" ls-files .evidence)" ]]; then
  echo "FAIL: .evidence/ files are tracked in git"
  fail=1
fi

echo "4) Checking YAML flows..."
python3 - "$E2E_ROOT/flows" <<'PY' || fail=1
import glob, os, sys

flows_dir = sys.argv[1]
files = sorted(glob.glob(os.path.join(flows_dir, "**", "*.yaml"), recursive=True))
if not files:
    print("FAIL: no YAML flows found")
    sys.exit(1)

try:
    import yaml  # type: ignore
except ImportError:
    # Fallback: ensure files are non-empty and valid UTF-8
    for f in files:
        text = open(f, encoding="utf-8").read().strip()
        if not text:
            print(f"FAIL: empty flow {f}")
            sys.exit(1)
    print(f"OK: {len(files)} flow files checked (UTF-8/non-empty; PyYAML not installed)")
    sys.exit(0)

errors = 0
for f in files:
    try:
        list(yaml.safe_load_all(open(f, encoding="utf-8")))
    except Exception as exc:
        print(f"FAIL: invalid YAML in {f}: {exc}")
        errors += 1

if errors:
    sys.exit(1)
print(f"OK: {len(files)} YAML flows valid")
PY

echo "4b) Checking flows/known-failures.tsv (header, WORKS-id, expira, flow existente)..."
# Branch atual (E2E_CHECK_BRANCH > GITHUB_HEAD_REF > git): entrada cuja WORKS-id é a WI
# da branch (*WORKS-<n>*) gera WARN, não falha — a quarentena é da própria tarefa.
CHECK_BRANCH="${E2E_CHECK_BRANCH:-${GITHUB_HEAD_REF:-$(git -C "$E2E_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || true)}}"
python3 - "$E2E_ROOT/flows" "$CHECK_BRANCH" <<'PY' || fail=1
import datetime, os, re, sys

flows_dir = sys.argv[1]
branch = sys.argv[2] if len(sys.argv) > 2 else ""
m = re.search(r"WORKS-(\d+)", branch, re.IGNORECASE)
branch_wi = f"WORKS-{m.group(1)}" if m else None
path = os.path.join(flows_dir, "known-failures.tsv")
if not os.path.exists(path):
    print("FAIL: flows/known-failures.tsv ausente (mantenha ao menos o cabeçalho)")
    sys.exit(1)
header = ["flow", "motivo", "WORKS-id", "expira"]
today = datetime.date.today()
errors = 0
with open(path, encoding="utf-8") as fh:
    lines = fh.read().splitlines()
if not lines or lines[0].split("\t") != header:
    print("FAIL: known-failures.tsv: cabeçalho deve ser " + "\\t".join(header))
    sys.exit(1)
for n, line in enumerate(lines[1:], start=2):
    if not line.strip() or line.startswith("#"):
        continue
    cols = line.split("\t")
    if len(cols) != 4:
        print(f"FAIL: known-failures.tsv:{n}: esperadas 4 colunas separadas por TAB, achei {len(cols)}")
        errors += 1
        continue
    flow, motivo, works, expira = (c.strip() for c in cols)
    name = flow if flow.endswith(".yaml") else flow + ".yaml"
    if not os.path.isfile(os.path.join(flows_dir, name)):
        print(f"FAIL: known-failures.tsv:{n}: flow inexistente '{flow}' (caminho relativo a flows/)")
        errors += 1
    if not motivo:
        print(f"FAIL: known-failures.tsv:{n}: motivo vazio")
        errors += 1
    if not re.fullmatch(r"WORKS-\d+", works):
        print(f"FAIL: known-failures.tsv:{n}: WORKS-id ausente/inválido '{works}' (ex.: WORKS-58)")
        errors += 1
    elif branch_wi and works.upper() == branch_wi:
        print(f"WARN: known-failures.tsv:{n}: '{flow}' está em quarentena pela WI da branch atual ({branch_wi}, branch '{branch}'): corrija o flow nesta tarefa antes do merge")
    try:
        exp = datetime.date.fromisoformat(expira)
    except ValueError:
        print(f"FAIL: known-failures.tsv:{n}: expira inválida '{expira}' (YYYY-MM-DD)")
        errors += 1
        continue
    if exp < today:
        print(f"FAIL: known-failures.tsv:{n}: entrada vencida em {expira} ('{flow}'): corrija o flow ou renove com motivo")
        errors += 1
if errors:
    sys.exit(1)
print(f"OK: known-failures.tsv ({len([l for l in lines[1:] if l.strip() and not l.startswith('#')])} entrada(s))")
PY

echo "4c) Testing run-suite.sh classify_group (KNOWN x NOVA, seed/cenário, smoke)..."
CLASSIFY_OUT="$(mktemp)"
trap 'rm -f "$CLASSIFY_OUT"' EXIT
bash "$E2E_ROOT/scripts/test-classify.sh" >"$CLASSIFY_OUT" 2>&1 || { cat "$CLASSIFY_OUT"; fail=1; }
tail -1 "$CLASSIFY_OUT"; rm -f "$CLASSIFY_OUT"

echo "4d) Checking flow lint rules (animação, timeout, recarga, tapOn, tamanho, retry, scroll)..."
run_flow_lint || fail=1

echo "4e) Testing the flow lint (test-check-e2e.sh: casos bons e ruins por regra)..."
LINT_TEST_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-check-e2e.sh" >"$LINT_TEST_OUT" 2>&1 || { cat "$LINT_TEST_OUT"; fail=1; }
tail -1 "$LINT_TEST_OUT"; rm -f "$LINT_TEST_OUT"

# Escalonador e teardown do `ocom` (WORKS-69): só bash + cópia temporária, sem stack.
echo "4f) Testing run-suite.sh scheduler (test-lpt.sh: ocom por último/worker efêmero)..."
LPT_TEST_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-lpt.sh" >"$LPT_TEST_OUT" 2>&1 || { cat "$LPT_TEST_OUT"; fail=1; }
tail -1 "$LPT_TEST_OUT"; rm -f "$LPT_TEST_OUT"

echo "4g) Testing waha-group.sh teardown (test-waha-teardown.sh: skip x reboot da API)..."
WAHA_TEARDOWN_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/tests/test-waha-teardown.sh" >"$WAHA_TEARDOWN_OUT" 2>&1 || { cat "$WAHA_TEARDOWN_OUT"; fail=1; }
tail -1 "$WAHA_TEARDOWN_OUT"; rm -f "$WAHA_TEARDOWN_OUT"

echo "4h) Testing Maestro binary resolution (test-maestro-bin.sh: fork no cache, opt-out, MAESTRO_BIN)..."
MAESTRO_BIN_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-maestro-bin.sh" >"$MAESTRO_BIN_OUT" 2>&1 || { cat "$MAESTRO_BIN_OUT"; fail=1; }
tail -1 "$MAESTRO_BIN_OUT"; rm -f "$MAESTRO_BIN_OUT"

echo "4i) Testing impact -> groups mapping (test-e2e-impactado.sh: front, API, Semantics)..."
IMPACTO_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-e2e-impactado.sh" >"$IMPACTO_OUT" 2>&1 || { cat "$IMPACTO_OUT"; fail=1; }
tail -1 "$IMPACTO_OUT"; rm -f "$IMPACTO_OUT"

echo "4j) Testing portless session isolation (test-portless.sh: nomes, CORS, rotas por sessão)..."
PORTLESS_TEST_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-portless.sh" >"$PORTLESS_TEST_OUT" 2>&1 || { cat "$PORTLESS_TEST_OUT"; fail=1; }
tail -1 "$PORTLESS_TEST_OUT"; rm -f "$PORTLESS_TEST_OUT"

echo "4k) Testing Flutter Web profile mode (test-web-profile.sh: cache por SHA, servidor estático)..."
WEB_PROFILE_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-web-profile.sh" >"$WEB_PROFILE_OUT" 2>&1 || { cat "$WEB_PROFILE_OUT"; fail=1; }
tail -1 "$WEB_PROFILE_OUT"; rm -f "$WEB_PROFILE_OUT"

echo "4l) Checking orphan flows (todo *.yaml de flows/ registrado em run-suite.sh)..."
run_orphan_flows_check || fail=1

# Todo `id:` dos flows precisa existir como Semantics(identifier:) no Flutter (WORKS-71).
# Em CI isolado do e2e-maestro o front pode não estar no disco: aí é SKIP, não falha.
SEMANTICS_FRONT="${FRONT_DIR:-$E2E_ROOT/../flutter-workshop-front}"
echo "4m) Checking Semantics(identifier:) coverage of the flows (semantics-index.sh --check-flows)..."
if [[ -d "$SEMANTICS_FRONT/lib" ]]; then
  SEMANTICS_OUT="$(mktemp)"
  bash "$E2E_ROOT/scripts/semantics-index.sh" --front-dir "$SEMANTICS_FRONT" \
      --flows-dir "$FLOWS_DIR" --check-flows >"$SEMANTICS_OUT" 2>&1 || fail=1
  cat "$SEMANTICS_OUT"
  rm -f "$SEMANTICS_OUT"
else
  echo "SKIP: front Flutter não encontrado em $SEMANTICS_FRONT (defina FRONT_DIR para auditar os ids dos flows)"
fi

echo "4n) Testing semantics-index.sh (test-semantics-index.sh: índice TSV/JSON, filtro, --check-flows)..."
SEMANTICS_TEST_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-semantics-index.sh" >"$SEMANTICS_TEST_OUT" 2>&1 || { cat "$SEMANTICS_TEST_OUT"; fail=1; }
tail -1 "$SEMANTICS_TEST_OUT"; rm -f "$SEMANTICS_TEST_OUT"

echo "4o) Testing run-matrix.sh (test-run-matrix.sh: bootstrap/teardown da suíte paralela)..."
RUN_MATRIX_OUT="$(mktemp)"
bash "$E2E_ROOT/scripts/test-run-matrix.sh" >"$RUN_MATRIX_OUT" 2>&1 || { cat "$RUN_MATRIX_OUT"; fail=1; }
tail -1 "$RUN_MATRIX_OUT"; rm -f "$RUN_MATRIX_OUT"

# test-doctor-triage.sh chega com WORKS-74 (doctor/triage); roda quando existir.
if [[ -f "$E2E_ROOT/scripts/test-doctor-triage.sh" ]]; then
  echo "4p) Testing doctor/triage guards (test-doctor-triage.sh)..."
  DOCTOR_TRIAGE_OUT="$(mktemp)"
  bash "$E2E_ROOT/scripts/test-doctor-triage.sh" >"$DOCTOR_TRIAGE_OUT" 2>&1 || { cat "$DOCTOR_TRIAGE_OUT"; fail=1; }
  tail -1 "$DOCTOR_TRIAGE_OUT"; rm -f "$DOCTOR_TRIAGE_OUT"
fi

if (( fail != 0 )); then
  echo "check-e2e.sh FAILED"
  exit 1
fi

echo "5) Checking flows do not use fragile coordinate taps (point:)..."
if grep -rnE '^\s+point:' "$E2E_ROOT/flows/"; then
  echo "FAIL: flows must use Semantics(identifier:), not fragile coordinate taps (point:)"
  exit 1
fi
echo "check-e2e.sh PASSED"
