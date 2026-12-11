#!/usr/bin/env bash
set -euo pipefail

# Índice determinístico dos identificadores de acessibilidade expostos pelo Flutter
# (`Semantics(identifier: ...)`) e verificador dos seletores `id:` usados nos flows
# Maestro (WORKS-71).
#
# Somente leitura: lê `lib/**/*.dart` do front e `flows/**/*.yaml` do e2e. Nunca toca em
# banco, stack ou em qualquer serviço — dá para rodar em CI isolado (quando o diretório
# do front não existe, quem chama decide: check-e2e.sh emite SKIP sem falhar).
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FRONT_DIR="${FRONT_DIR:-$E2E_ROOT/../flutter-workshop-front}"
FLOWS_DIR="$E2E_ROOT/flows"
FILTER=""
JSON=0
CHECK_FLOWS=0

usage() {
  cat <<'USAGE'
Uso: semantics-index.sh [opções]

Índice dos `Semantics(identifier:)` do Flutter e verificador dos `id:` dos flows
Maestro. Somente leitura (não sobe nem derruba banco/stack).

  --front-dir DIR    raiz do projeto Flutter (padrão: $FRONT_DIR, depois
                     <e2e-root>/../flutter-workshop-front)
  --flows-dir DIR    diretório de flows Maestro (padrão: <e2e-root>/flows)
  --filter REGEX     filtra a saída por identificador ou caminho do .dart
                     (substring/regex, case-insensitive)
  --json             emite JSON: [{"id","pattern","file","line","dynamic"}, ...]
  --check-flows      modo verificador: todo `id:` dos flows precisa existir no índice
                     do Flutter; falha (exit 1) listando <flow>:<linha> + `id:`
  -h | --help        mostra esta ajuda

Saída padrão (TSV estável, ordenado por id, arquivo e linha):

  <id>\t<lib/.../arquivo.dart>:<linha>

O índice traz os identificadores que o Dart declara: `identifier: 'x'`,
`semanticsIdentifier:`, `copySemanticsIdentifier:`, `semanticsId:`, valores de
constantes/campos com papel semântico e o resultado de helpers locais
(`String _identifier(String el) => 'settings.messages.$_key.$el'` → `...$_key.body`).
Interpolação (`${customer.customerId}`) vira o wildcard `[^.]+` no campo `pattern` e
marca `dynamic: true`, mantendo o template original em `id`.

Widgets do front montam ids por composição (`'$semanticsPrefix.close'`,
`'$semanticsIdentifier.$item'`); isso não gera linha no índice — o verificador expande a
composição na hora de casar os `id:` dos flows, seguindo o nome do prefixo/identificador
recebido por cada widget, inclusive quando um objeto o carrega até lá
(`Dialog.show(semanticsPrefix: check.dialogSemanticsPrefix)`). Prefixo declarado fora de
qualquer widget (`const _prefix = '...'` no topo do arquivo) só expande no próprio arquivo
e no widget que o recebe por argumento (`WsPhotoGrid(semanticsPrefix: _prefix)`): sufixo de
outro widget não vira id. Nada de identificador hardcoded aqui.

No modo `--check-flows`:
  * `id:` literal (inclusive com `${VAR}` Maestro, comparado ao template) precisa casar
    com algum identificador do índice;
  * `id:` que é regex Maestro (`.*`, `\.`, `\d`, `[...]`, `(...)`, `^`, `$`) casa com os
    templates do índice e com o valor concreto que a regex descreve;
  * `${VAR}` puro é ignorado (contado no resumo);
  * `id:` sem namespace (sem `.` e sem regex, ex.: rótulo do Material como
    "Inserir data") não é identificador de Semantics: ignorado e contado no resumo.

Exemplos:
  bash scripts/semantics-index.sh --filter customersList
  bash scripts/semantics-index.sh --json | jq '.[] | select(.dynamic)'
  bash scripts/semantics-index.sh --check-flows
USAGE
}

while (( $# )); do
  case "$1" in
    --front-dir) FRONT_DIR="${2:?--front-dir exige um diretório}"; shift 2 ;;
    --flows-dir) FLOWS_DIR="${2:?--flows-dir exige um diretório}"; shift 2 ;;
    --filter) FILTER="${2:?--filter exige uma regex}"; shift 2 ;;
    --json) JSON=1; shift ;;
    --check-flows) CHECK_FLOWS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "semantics-index.sh: argumento desconhecido: $1" >&2; usage >&2; exit 2 ;;
  esac
done

exec python3 - "$FRONT_DIR" "$FLOWS_DIR" "$FILTER" "$JSON" "$CHECK_FLOWS" <<'PY'
import glob
import json
import os
import re
import sys

front_dir, flows_dir, filt, as_json, check_flows = sys.argv[1:6]
as_json = as_json == "1"
check_flows = check_flows == "1"

# Nome de parâmetro/constante que carrega identificador de acessibilidade:
# `identifier`, `semanticsIdentifier`, `copySemanticsIdentifier`, `semanticsId`...
SEMANTIC_NAME = re.compile(r"(?i)(identifier|semantics_?id)")
PREFIX_NAME = re.compile(r"(?i)prefix")
IDENTIFIER, PREFIX = "identifier", "prefix"
INTERP = re.compile(r"\$\{[^}]*\}|\$[A-Za-z_][A-Za-z0-9_]*")
# Interpolação no início da string seguida de ponto: composição de widget
# (`'$semanticsPrefix.notifyCustomer'`, `'${widget.semanticsIdentifier}.clear'`).
COMPOSITION = re.compile(r"^\$\{?\s*(?:widget\.|this\.)?([A-Za-z_][A-Za-z0-9_]*)\s*\}?\.")
# Nomes de família no lado da composição (`$identifier.`, `$semanticsIdentifier.`).
# No lado da base, só `PREFIX` e `BASE_ARGS` entram em expansão (`identifier:` é terminal).
FAMILIES = {
    PREFIX: {"prefix", "semanticsprefix"},
    IDENTIFIER: {"identifier", "semanticsidentifier", "semanticsid"},
}
# Só esses argumentos recebem um valor que o widget filho ainda compõe; `identifier:` é
# id terminal (o `Semantics` do próprio widget).
BASE_ARGS = {"semanticsidentifier", "semanticsprefix"}
REGEX_META = set("\\*+?[]()^$|")
MARK = "\x00"


def normalize_name(name):
    """`widget.semanticsIdentifier` / `_prefix` -> `semanticsidentifier` / `prefix`."""
    if not name:
        return ""
    for prefix in ("widget.", "this."):
        if name.startswith(prefix):
            name = name[len(prefix):]
            break
    return name.lstrip("_").lower()


def role_of(name):
    """Papel de composição de um nome (`semanticsPrefix`, `_prefix`, `...Identifier`)."""
    if not name:
        return None
    if PREFIX_NAME.search(name):
        return PREFIX
    if SEMANTIC_NAME.search(name):
        return IDENTIFIER
    return None


def iter_dart_strings(src):
    """(início, fim, linha, conteúdo) de cada string literal Dart fora de comentários.

    O conteúdo mantém interpolações (`$var`, `${expr}`) intactas e devolve os escapes já
    resolvidos (`\\'` -> `'`), que é o que o runtime enxerga.
    """
    out = []
    i, n, line = 0, len(src), 1
    while i < n:
        ch = src[i]
        if src.startswith("//", i):
            j = src.find("\n", i)
            if j < 0:
                break
            i = j
            continue
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            if j < 0:
                break
            line += src.count("\n", i, j)
            i = j + 2
            continue
        raw = False
        start = i
        if ch in "rR" and i + 1 < n and src[i + 1] in "'\"":
            if not (i > 0 and (src[i - 1].isalnum() or src[i - 1] in "_$")):
                raw = True
                start = i + 1
                ch = src[start]
        if ch in "'\"":
            triple = src[start:start + 3] == ch * 3
            delim = ch * 3 if triple else ch
            first_line = line
            buf = []
            j = start + len(delim)
            while j < n:
                if not raw and src[j] == "\\" and j + 1 < n:
                    nxt = src[j + 1]
                    buf.append({"n": "\n", "t": "\t", "r": "\r"}.get(nxt, nxt))
                    if nxt == "\n":
                        line += 1
                    j += 2
                    continue
                if src.startswith(delim, j):
                    break
                if src[j] == "\n":
                    line += 1
                buf.append(src[j])
                j += 1
            end = min(j + len(delim), n)
            out.append((start, end, first_line, "".join(buf)))
            i = end
            continue
        if ch == "\n":
            line += 1
        i += 1
    return out


def blank(src, spans):
    """Mascara strings/comentários mantendo offsets e linhas (marcador `MARK`)."""
    buf = list(src)
    for start, end in spans:
        for k in range(start, end):
            if buf[k] != "\n":
                buf[k] = MARK
    return "".join(buf)


def skip_ws(src, i):
    n = len(src)
    while i < n and src[i] in " \t\r\n":
        i += 1
    return i


def template_to_pattern(template):
    """Regex equivalente ao template: interpolações viram `[^.]+`."""
    out = []
    pos = 0
    for m in INTERP.finditer(template):
        out.append(re.escape(template[pos:m.start()]))
        out.append("[^.]+")
        pos = m.end()
    out.append(re.escape(template[pos:]))
    return "".join(out)


def is_dynamic(template):
    return bool(INTERP.search(template))


def sample_of_template(template):
    """Instância concreta do template (interpolações -> `X`), para casar com regex."""
    return INTERP.sub("X", template)


def compatible(role, comp_name, base_name):
    """O sufixo do widget compõe com essa base? (mesmo papel e mesmo nome/família)."""
    if comp_name == base_name:
        return True
    family = FAMILIES.get(role, set())
    return comp_name in family and base_name in family


def unregex(pattern):
    """Aproximação concreta de uma regex Maestro (para casar com os templates)."""
    out = []
    i, n = 0, len(pattern)
    while i < n:
        c = pattern[i]
        if c == "\\" and i + 1 < n:
            nxt = pattern[i + 1]
            out.append({"d": "1", "w": "x", "s": " "}.get(nxt, nxt))
            i += 2
            continue
        if c == "[":
            j = pattern.find("]", i + 1)
            if j > 0:
                out.append("X")
                i = j + 1
                continue
        if c == "(":
            depth, k = 1, i + 1
            while k < n:
                if pattern[k] == "\\":
                    k += 2
                    continue
                if pattern[k] == "(":
                    depth += 1
                elif pattern[k] == ")":
                    depth -= 1
                    if depth == 0:
                        break
                k += 1
            group = re.sub(r"^\?:", "", pattern[i + 1:k])
            out.append(unregex(group.split("|")[0]))
            i = k + 1
            if i < n and pattern[i] in "?*+":
                i += 1
            continue
        if c in "*+?^$":
            i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def enclosing_widget_class(masked, pos):
    """Nome da classe/widget Dart onde `pos` está declarado (`_FooState<T>` -> `Foo`)."""
    best = None
    for m in re.finditer(
        r"\bclass\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*<[^>]*>)?\s*"
        r"(?:extends\s+State\s*<\s*([A-Za-z_][A-Za-z0-9_]*)(?:\s*<[^>]*>)?\s*>)?",
        masked[:pos],
    ):
        cls = m.group(2) or m.group(1)
        best = cls.lstrip("_")
    return best


def enclosing_call_widget(masked, arg_pos):
    """Nome do construtor/widget cuja lista de argumentos contém `arg_pos`."""
    depth = 0
    i = arg_pos - 1
    while i >= 0:
        c = masked[i]
        if c in ")]}":
            depth += 1
        elif c in "([{":
            if depth == 0:
                if c != "(":
                    return None
                j = i - 1
                while j >= 0 and masked[j] in " \t\r\n":
                    j -= 1
                # Pula argumentos genéricos `<Foo, Bar>` antes de `(`.
                if j >= 0 and masked[j] == ">":
                    gdepth = 1
                    j -= 1
                    while j >= 0 and gdepth > 0:
                        if masked[j] == ">":
                            gdepth += 1
                        elif masked[j] == "<":
                            gdepth -= 1
                        j -= 1
                    while j >= 0 and masked[j] in " \t\r\n":
                        j -= 1
                end = j + 1
                while j >= 0 and (masked[j].isalnum() or masked[j] in "_."):
                    j -= 1
                callee = masked[j + 1:end]
                if not callee:
                    return None
                # `Foo.named` -> `Foo`; `pkg.Foo` -> `Foo`
                parts = callee.split(".")
                for part in parts:
                    if part and part[0].isupper():
                        return part
                return parts[0].lstrip("_")
            depth -= 1
        i -= 1
    return None


FORWARD = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*[!?]?\.\s*([A-Za-z_][A-Za-z0-9_]*)\s*$")
# Argumento entregue por variável simples: `semanticsPrefix: _prefix`.
PASS_VALUE = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*[!?]?\s*$")


def declared_type(masked, name, pos):
    """Classe de `name` no arquivo: segue `final x = widget.y;` até a declaração tipada."""
    alias = None
    for m in re.finditer(
        r"\b(?:final|var)\s+%s\s*=\s*(?:widget\.|this\.)?([A-Za-z_][A-Za-z0-9_]*)\s*;"
        % re.escape(name),
        masked[:pos],
    ):
        alias = m.group(1)
    m = re.search(
        r"\b([A-Z][A-Za-z0-9_]*)(?:\s*<[^;(){}]*>)?\s*\??\s+%s\s*[;,)=]"
        % re.escape(alias or name),
        masked,
    )
    return m.group(1) if m else None


def collect_index():
    """Templates declarados no Dart + templates relativos de composição dos widgets."""
    dart_files = sorted(
        path
        for path in glob.glob(
            os.path.join(front_dir, "lib", "**", "*.dart"), recursive=True
        )
        if os.path.isfile(path)
    )
    if not dart_files:
        sys.stderr.write(
            "semantics-index.sh: nenhum .dart em %s/lib (use --front-dir)\n" % front_dir
        )
        sys.exit(2)

    entries = set()  # (template, arquivo relativo, linha)
    bases = []       # (template, nome, papel, caller_widget, arquivo, linha)
    comps = []       # (resto, nome, papel, arg, comp_widget, callee_widget, arquivo, linha)
    forwards = []    # (classe do objeto, campo, argumento, papel, widget que recebe)
    passes = []      # (arquivo, nome, papel, widget) que RECEBE um prefixo por argumento
    delegates = {}   # widget pai -> set(widget filho que recebe semanticsIdentifier/Prefix repassado)

    for path in dart_files:
        rel = os.path.relpath(path, front_dir)
        with open(path, encoding="utf-8", errors="replace") as fh:
            src = fh.read()
        literals = iter_dart_strings(src)
        masked = blank(src, [(s, e) for s, e, _l, _c in literals])
        starts = {s: (e, l, c) for s, e, l, c in literals}
        helpers = {}  # nome do helper local ao arquivo -> (parâmetro, template)

        # -- helpers de composição: `String _x(String el) => '...$el...'` --------
        for m in re.finditer(
            r"String\??\s+([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*String\s+"
            r"([A-Za-z_][A-Za-z0-9_]*)\s*\)[^{;]*?(?:=>|\{)\s*",
            masked,
        ):
            name, param = m.group(1), m.group(2)
            at = skip_ws(masked, m.end())
            if at not in starts:
                continue
            template = starts[at][2]
            if param in template:
                helpers[name] = (param, template)

        def resolve(at, starts=starts, helpers=helpers):
            """Template do literal, resolvendo chamada de helper local."""
            before = masked[max(0, at - 80):at]
            m = re.search(r"([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*$", before)
            if m and m.group(1) in helpers:
                param, template = helpers[m.group(1)]
                lit = starts[at][2]
                return template.replace("${%s}" % param, lit).replace("$" + param, lit)
            return starts[at][2]

        def add_value(at, arg_name, role, caller_widget=None, rel=rel, starts=starts, masked=masked):
            """Registra um valor de posição semântica (id direto ou composição)."""
            template = resolve(at)
            line = starts[at][1]
            m = COMPOSITION.match(template)
            if m:
                c_role = role_of(m.group(1))
                if c_role is not None:
                    comps.append(
                        (
                            template[m.end() - 1:],
                            normalize_name(m.group(1)),
                            c_role,
                            normalize_name(arg_name),
                            enclosing_widget_class(masked, at),
                            caller_widget,
                            rel,
                            line,
                        )
                    )
                return
            entries.add((template, rel, line))
            bases.append((template, normalize_name(arg_name), role, caller_widget, rel, line))

        # -- argumentos `*Identifier:` / `*SemanticsId:` / `*Prefix:` ------------
        arg_spans = []
        for m in re.finditer(
            r"(?<![A-Za-z0-9_$])([A-Za-z_][A-Za-z0-9_]*)\s*:", masked
        ):
            name = m.group(1)
            role = role_of(name)
            if role is None:
                continue
            caller_widget = enclosing_call_widget(masked, m.start())
            depth, k = 0, m.end()
            while k < len(masked):
                c = masked[k]
                if c in "([{":
                    depth += 1
                elif c in ")]}":
                    if depth == 0:
                        break
                    depth -= 1
                elif c == "," and depth == 0:
                    break
                k += 1
            arg_spans.append((m.end(), k))
            found_lit = False
            for lit_start in starts:
                if m.end() <= lit_start < k:
                    add_value(lit_start, name, role, caller_widget)
                    found_lit = True
            # Prefixo carregado por um objeto: `Dialog.show(semanticsPrefix: check.prefix)`.
            # Só vale para a classe declarada do objeto, não para qualquer campo homônimo.
            fwd = None if found_lit else FORWARD.match(masked[m.end():k])
            if fwd and caller_widget and fwd.group(1) not in ("widget", "this"):
                holder = declared_type(masked, fwd.group(1), m.start())
                if holder:
                    forwards.append((
                        holder, normalize_name(fwd.group(2)), normalize_name(name),
                        role, caller_widget,
                    ))
            # Valor entregue por variável: `WsPhotoGrid(semanticsPrefix: _prefix)` — o
            # widget construído é quem RECEBE o prefixo. É o que escopa o prefixo
            # declarado fora de qualquer widget (`const _prefix = '...'` no topo do
            # arquivo) aos widgets que de fato o recebem.
            if not found_lit and caller_widget:
                pv = PASS_VALUE.match(masked[m.end():k])
                if pv:
                    passes.append(
                        (rel, normalize_name(pv.group(1)), role, caller_widget)
                    )
            # Repasse de `semanticsIdentifier`/`semanticsPrefix` do widget pai ao filho:
            # ex.: `NotifyCustomerControls(semanticsPrefix: _prefix)`.
            if not found_lit and caller_widget and (role == PREFIX or normalize_name(name) in BASE_ARGS):
                owner = enclosing_widget_class(masked, m.start())
                if owner and owner != caller_widget:
                    delegates.setdefault(owner, set()).add(caller_widget)

        # `id:` de um modelo consumido em `identifier: spec.id` (abas, cards): o id
        # terminal nasce no dado, não no `Semantics`. Regra local ao arquivo.
        if any(re.search(r"\.\s*id\b", masked[a:b]) for a, b in arg_spans):
            for m in re.finditer(r"(?<![A-Za-z0-9_$])(id)\s*:", masked):
                depth, k = 0, m.end()
                while k < len(masked):
                    c = masked[k]
                    if c in "([{":
                        depth += 1
                    elif c in ")]}":
                        if depth == 0:
                            break
                        depth -= 1
                    elif c == "," and depth == 0:
                        break
                    k += 1
                arg_spans.append((m.end(), k))
                for lit_start in starts:
                    if m.end() <= lit_start < k:
                        add_value(lit_start, m.group(1), IDENTIFIER)

        # -- constantes/getters com papel semântico (`semanticsPrefix = '...'`) --
        for m in re.finditer(
            r"(?<![A-Za-z0-9_$.])([A-Za-z_][A-Za-z0-9_]*)\s*(?:=>|=)\s*", masked
        ):
            name = m.group(1)
            role = role_of(name)
            if role is None:
                continue
            at = skip_ws(masked, m.end())
            if at not in starts or any(a <= at < b for a, b in arg_spans):
                continue
            add_value(at, name, role, enclosing_widget_class(masked, at))

        # -- composições em `return '$identifier....'` dentro de widgets ---------
        # Ex.: `String? _optionIdentifier(...) { return '$identifier.${...}'; }`
        for m in re.finditer(r"\breturn\s+", masked):
            at = skip_ws(masked, m.end())
            if at not in starts or any(a <= at < b for a, b in arg_spans):
                continue
            template = starts[at][2]
            cm = COMPOSITION.match(template)
            if cm and role_of(cm.group(1)) is not None:
                add_value(at, cm.group(1), role_of(cm.group(1)), enclosing_widget_class(masked, at))

    # O literal entregue ao objeto vira base do widget que o recebe.
    for tpl, bname, _role, caller, rel, line in list(bases):
        for holder, field, arg, role, target in forwards:
            if caller == holder and bname == field:
                bases.append((tpl, arg, role, target, rel, line))

    return entries, bases, comps, delegates, passes, len(dart_files)


def reachable_widgets(root, delegates):
    """Conjunto de widgets alcançáveis a partir de `root` por repasse de argumento."""
    if not root:
        return set()
    seen = {root}
    stack = [root]
    while stack:
        cur = stack.pop()
        for nxt in delegates.get(cur, ()):
            if nxt not in seen:
                seen.add(nxt)
                stack.append(nxt)
    return seen


def receivers_of(rel, bname, b_role, passes, delegates):
    """Widgets que recebem este prefixo por argumento (`X(semanticsPrefix: _prefix)`)."""
    out = set()
    for prel, pname, prole, target in passes:
        if prel != rel or prole != b_role or not target:
            continue
        if not compatible(b_role, pname, bname):
            continue
        out |= reachable_widgets(target, delegates)
    return out


def widget_matches(
    caller_widget, comp_widget, comp_rest, delegates, comp_rel=None, base=None
):
    """Restringe composição ao widget (ou sub-widget delegado) que a declara.

    `base` = (arquivo, widgets que recebem o valor), só para bases declaradas fora de
    qualquer widget (ex.: `const _prefix = 'orderDetails.photos'` no topo do arquivo):
    esse valor (const privada) só é composto no próprio arquivo ou no widget que o
    recebe por argumento — nunca com os sufixos de qualquer widget do front.
    """
    if comp_widget and caller_widget:
        return comp_widget in reachable_widgets(caller_widget, delegates)
    if base is not None:
        base_rel, receivers = base
        # No próprio arquivo a const está em escopo: qualquer widget dele compõe
        # (`'$_prefix.upload.${upload.number}'` na mesma página).
        if comp_rel is not None and comp_rel == base_rel:
            return True
        # Fora do arquivo, só quem recebe o valor por argumento: sem isso um prefixo de
        # arquivo inventaria ids com o sufixo de qualquer widget do front.
        return bool(comp_widget) and comp_widget in receivers
    # Sufixos dinâmicos só expandem com match explícito do widget chamador.
    if is_dynamic(comp_rest) and comp_widget:
        return False
    return True


def expand_composition(bases, comps, delegates, passes):
    """Ids que só existem em runtime: `<base><sufixo>` dos widgets do front."""
    expanded = set()
    for tpl, bname, b_role, caller_widget, rel, line in bases:
        if b_role != PREFIX and bname not in BASE_ARGS:
            continue
        base = None
        if not caller_widget:
            base = (rel, receivers_of(rel, bname, b_role, passes, delegates))
        for rest, cname, c_role, _arg, comp_widget, _c_callee, crel, _cline in comps:
            if b_role != c_role or not compatible(c_role, cname, bname):
                continue
            if not widget_matches(
                caller_widget, comp_widget, rest, delegates, crel, base
            ):
                continue
            expanded.add((tpl + rest, rel, line))
    # Segundo nível: `semanticsIdentifier: '$_prefix.messageInput'` dentro de um widget
    # composto passa o id derivado para o widget filho (ex.: `CustomDropdown...`).
    derived = set()
    for rest, cname, c_role, arg, comp_widget, c_callee, crel, _cline in comps:
        if arg not in BASE_ARGS or is_dynamic(rest):
            continue
        for tpl, bname, b_role, caller_widget, rel, line in bases:
            if b_role != PREFIX and bname not in BASE_ARGS:
                continue
            if b_role != c_role or not compatible(c_role, cname, bname):
                continue
            base = None
            if not caller_widget:
                base = (rel, receivers_of(rel, bname, b_role, passes, delegates))
            if not widget_matches(
                caller_widget, comp_widget, rest, delegates, crel, base
            ):
                continue
            derived.add((tpl + rest, c_callee, rel, line))
    expanded |= {(tpl, rel, line) for tpl, _callee, rel, line in derived}
    for tpl, callee_widget, rel, line in derived:
        for rest, cname, _c_role, _arg, comp_widget, _c2_callee, _crel, _cline in comps:
            # O id derivado pode ser um prefixo (ex.: `'$_prefix.viewer'` entregue a
            # `WsPhotoViewer(semanticsPrefix: ...)`), então as composições do widget que
            # o recebe incluem tanto `semanticsIdentifier` quanto `semanticsPrefix`.
            if not (
                compatible(IDENTIFIER, cname, "semanticsidentifier")
                or compatible(PREFIX, cname, "semanticsprefix")
            ):
                continue
            if not widget_matches(callee_widget, comp_widget, rest, delegates):
                continue
            expanded.add((tpl + rest, rel, line))
    return expanded


def to_rows(triples):
    rows = []
    for template, rel, line in triples:
        rows.append(
            {
                "id": template,
                "pattern": template_to_pattern(template),
                "file": rel,
                "line": line,
                "dynamic": is_dynamic(template),
            }
        )
    rows.sort(key=lambda r: (r["id"], r["file"], r["line"]))
    return rows


def read_yaml_value(raw):
    """Valor de um `id:` do YAML, sem as aspas (`"..."` resolve `\\\\.`)."""
    value = raw.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        quote, inner = value[0], value[1:-1]
        if quote == '"':
            return re.sub(r"\\(.)", lambda m: {"n": "\n", "t": "\t"}.get(m.group(1), m.group(1)), inner)
        return inner.replace("''", "'")
    return re.sub(r"\s+#.*$", "", value)


def collect_flow_selectors():
    parser = re.compile(r"^\s*(?:-\s+)?id\s*:\s*(.+?)\s*$")
    flow_files = sorted(
        path
        for path in glob.glob(os.path.join(flows_dir, "**", "*.yaml"), recursive=True)
        if os.path.isfile(path)
    )
    selectors = []
    for path in flow_files:
        if os.path.basename(path) == "config.yaml":
            continue
        rel = os.path.relpath(path, flows_dir)
        with open(path, encoding="utf-8", errors="replace") as fh:
            for number, line in enumerate(fh, 1):
                if line.lstrip().startswith("#"):
                    continue
                m = parser.match(line.rstrip("\n"))
                if not m:
                    continue
                value = read_yaml_value(m.group(1))
                if value:
                    selectors.append((rel, number, value))
    return selectors


def compile_rows(rows):
    """Pré-compila os padrões do índice uma única vez antes de auditar os flows."""
    compiled = []
    for row in rows:
        try:
            index_rx = re.compile("^" + row["pattern"] + "$")
        except re.error:
            continue
        compiled.append((index_rx, sample_of_template(row["id"])))
    return compiled


def flow_literal_pattern(value):
    """Escapa trechos literais de `id:` preservando `${VAR}` do Maestro como `[^.]+`."""
    out = []
    pos = 0
    for m in re.finditer(r"\$\{[^}]*\}", value):
        out.append(re.escape(value[pos:m.start()]))
        out.append("[^.]+")
        pos = m.end()
    out.append(re.escape(value[pos:]))
    return "".join(out)


def flow_verdict(value, compiled_rows):
    """'ok' | 'var-only' | 'text-like' | 'missing' para um seletor `id:` do flow."""
    head, n_vars = re.subn(r"\$\{[^}]*\}", "", value)
    if n_vars and not head.strip():
        return "var-only"
    regex_like = bool(REGEX_META & set(head))
    if not regex_like and "." not in value:
        return "text-like"

    try:
        if regex_like:
            flow_rx = re.compile("^" + re.sub(r"\$\{[^}]*\}", "[^.]+", value) + "$")
            samples = {unregex(value)}
            samples |= {s.rstrip(".") for s in list(samples)}
        else:
            flow_rx = re.compile("^" + flow_literal_pattern(value) + "$")
            samples = set()
    except re.error:
        return "missing"

    for index_rx, sample_id in compiled_rows:
        if not regex_like and index_rx.fullmatch(value):
            return "ok"
        if flow_rx.fullmatch(sample_id):
            return "ok"
        if samples and any(index_rx.fullmatch(s) for s in samples):
            return "ok"
    return "missing"


entries, bases, comps, delegates, passes, dart_files = collect_index()
index_rows = to_rows(entries)

if check_flows:
    if not os.path.isdir(flows_dir):
        sys.stderr.write(
            "semantics-index.sh: diretório de flows ausente: %s\n" % flows_dir
        )
        sys.exit(2)
    check_rows = index_rows + to_rows(expand_composition(bases, comps, delegates, passes))
    compiled_rows = compile_rows(check_rows)
    selectors = collect_flow_selectors()
    orphans, var_only, text_like, audited = [], 0, 0, 0
    for rel, number, value in selectors:
        verdict = flow_verdict(value, compiled_rows)
        if verdict == "var-only":
            var_only += 1
        elif verdict == "text-like":
            text_like += 1
        else:
            audited += 1
            if verdict == "missing":
                orphans.append((rel, number, value))

    dynamic = sum(1 for row in index_rows if row["dynamic"])
    print(
        "OK: índice de Semantics: %d identificador(es) em %d arquivo(s) Dart "
        "(%d estático(s), %d dinâmico(s))"
        % (len(index_rows), dart_files, len(index_rows) - dynamic, dynamic)
    )
    print(
        "%s: %d seletor(es) `id:` auditado(s) em flows/ (%d variável pura ignorada, "
        "%d rótulo sem namespace ignorado)"
        % ("FAIL" if orphans else "OK", audited, var_only, text_like)
    )
    if orphans:
        for rel, number, value in orphans:
            print(
                "FAIL flows/%s:%d: id '%s' não encontrado em %s"
                % (rel, number, value, front_dir)
            )
        print(
            "Como corrigir: exponha `Semantics(identifier: '<id>')` no Flutter ou corrija "
            "o `id:` do flow."
        )
        sys.exit(1)
    sys.exit(0)

rows = index_rows
if filt:
    try:
        rx = re.compile(filt, re.IGNORECASE)
    except re.error as exc:
        sys.stderr.write("semantics-index.sh: --filter inválido: %s\n" % exc)
        sys.exit(2)
    rows = [r for r in rows if rx.search(r["id"]) or rx.search(r["file"])]

if as_json:
    print(json.dumps(rows, ensure_ascii=False, indent=2))
else:
    for row in rows:
        print("%s\t%s:%d" % (row["id"], row["file"], row["line"]))
PY
