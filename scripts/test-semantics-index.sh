#!/usr/bin/env bash
# Testes offline do semantics-index.sh (WORKS-71).
#
# Fixtures sintéticas em mktemp -d: front Flutter falso (Dart com identificadores
# estáticos, multilinha, interpolados, `semanticsIdentifier`/`copySemanticsIdentifier`,
# composição por prefixo e helper local) e flows Maestro falsos. Nada de Flutter,
# Maestro, banco ou stack — o script só lê arquivos.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IDX="$SCRIPT_DIR/semantics-index.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fails=0

# check <descrição> <valor-esperado> <valor-obtido>
check() {
  local desc="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then
    echo "ok   $desc"
  else
    echo "FAIL $desc: esperado '$want', obtido '$got'"
    fails=$((fails + 1))
  fi
}

# check_has <descrição> <trecho> <arquivo>
check_has() {
  local desc="$1" want="$2" file="$3"
  if grep -qF -- "$want" "$file"; then
    echo "ok   $desc"
  else
    echo "FAIL $desc: '$want' não encontrado"
    sed 's/^/     | /' "$file"
    fails=$((fails + 1))
  fi
}

# front <caso> <relativo>: escreve um .dart fictício no front do caso (Dart via stdin).
front() {
  local dir
  dir="$TMP/$1/lib/$(dirname "$2")"
  mkdir -p "$dir"
  cat >"$TMP/$1/lib/$2"
}

# flow <caso> <relativo>: escreve um flow YAML fictício (Maestro via stdin).
flow() {
  local dir
  dir="$TMP/$1/flows/$(dirname "$2")"
  mkdir -p "$dir"
  cat >"$TMP/$1/flows/$2"
}

# --- Caso 1: indexação (TSV e JSON) ------------------------------------------------
front c1 pages/cards.dart <<'DART'
import 'package:flutter/material.dart';

class Cards extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Semantics(
      identifier: 'newOrder.step1',
      child: Semantics(
        identifier:
            'duplicates.group.$groupId.merge',
        child: Semantics(
          semanticsIdentifier: 'customerDetail.edit',
          child: Semantics(
            copySemanticsIdentifier: "orderDetails.copyDocument",
            child: const SizedBox(),
          ),
        ),
      ),
    );
  }
}
DART

front c1 pages/order_card.dart <<'DART'
import 'package:flutter/material.dart';

class OrderCard extends StatelessWidget {
  final String orderId;

  const OrderCard({super.key, required this.orderId});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      identifier: 'ordersList.card.${orderId}',
      child: const SizedBox(),
    );
  }
}
DART

TSV1="$TMP/c1.tsv"
bash "$IDX" --front-dir "$TMP/c1" >"$TSV1" 2>&1
check "Caso 1: exit 0" "0" "$?"
check "Caso 1: 5 identificadores" "5" "$(wc -l <"$TSV1" | tr -d ' ')"
check_has "Caso 1: id estático com caminho:linha" \
  "newOrder.step1	lib/pages/cards.dart:7" "$TSV1"
check_has "Caso 1: id multilinha" \
  "duplicates.group.\$groupId.merge	lib/pages/cards.dart:10" "$TSV1"
check_has "Caso 1: semanticsIdentifier" \
  "customerDetail.edit	lib/pages/cards.dart:12" "$TSV1"
check_has "Caso 1: copySemanticsIdentifier com aspas duplas" \
  "orderDetails.copyDocument	lib/pages/cards.dart:14" "$TSV1"
check_has "Caso 1: id interpolado mantém o template" \
  "ordersList.card.\${orderId}	lib/pages/order_card.dart:11" "$TSV1"

JSON1="$TMP/c1.json"
bash "$IDX" --front-dir "$TMP/c1" --json >"$JSON1" 2>&1
python3 - "$JSON1" >"$TMP/c1.json.check" 2>&1 <<'PY'
import json
import sys

rows = json.load(open(sys.argv[1], encoding="utf-8"))
by_id = {row["id"]: row for row in rows}
dynamic = by_id["ordersList.card.${orderId}"]
static = by_id["newOrder.step1"]
multiline = by_id["duplicates.group.$groupId.merge"]
assert dynamic["pattern"] == r"ordersList\.card\.[^.]+", dynamic["pattern"]
assert dynamic["dynamic"] is True, dynamic
assert dynamic["file"] == "lib/pages/order_card.dart", dynamic
assert static["dynamic"] is False, static
assert static["pattern"] == r"newOrder\.step1", static
assert multiline["dynamic"] is True, multiline
assert multiline["pattern"] == r"duplicates\.group\.[^.]+\.merge", multiline
assert list(by_id) == sorted(by_id), "JSON fora de ordem"
print("json ok")
PY
check "Caso 1: JSON com pattern/dynamic/ordem" "json ok" "$(cat "$TMP/c1.json.check")"

# --- Caso 2: --filter (substring e regex, case-insensitive) ------------------------
check "Caso 2: filtro por substring (case-insensitive)" \
  "ordersList.card.\${orderId}	lib/pages/order_card.dart:11" \
  "$(bash "$IDX" --front-dir "$TMP/c1" --filter 'ORDERSLIST\.CARD')"
check "Caso 2: filtro por regex no id" "duplicates.group.\$groupId.merge	lib/pages/cards.dart:10" \
  "$(bash "$IDX" --front-dir "$TMP/c1" --filter 'duplicates\.group\.[^ ]*merge')"
EXPECTED_POR_ARQUIVO="$(cat <<'TSV'
customerDetail.edit	lib/pages/cards.dart:12
duplicates.group.$groupId.merge	lib/pages/cards.dart:10
newOrder.step1	lib/pages/cards.dart:7
orderDetails.copyDocument	lib/pages/cards.dart:14
TSV
)"
check "Caso 2: filtro por caminho do .dart" "$EXPECTED_POR_ARQUIVO" \
  "$(bash "$IDX" --front-dir "$TMP/c1" --filter 'pages/cards\.dart$' | sort)"

# --- Caso 3: --check-flows passa ---------------------------------------------------
front c3 pages/dialog_status.dart <<'DART'
import 'package:flutter/material.dart';

class DialogStatus extends StatelessWidget {
  final String semanticsPrefix;

  const DialogStatus({super.key, required this.semanticsPrefix});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      identifier: '$semanticsPrefix.close',
      child: Semantics(
        identifier: '$semanticsPrefix.confirm',
        child: const SizedBox(),
      ),
    );
  }
}
DART

front c3 pages/messages_card.dart <<'DART'
import 'package:flutter/material.dart';

class MessagesCard extends StatelessWidget {
  String get _key => 'SERVICE_ORDER_CREATED';

  String _identifier(String element) => 'settings.messages.$_key.$element';

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const DialogStatus(semanticsPrefix: 'dialog.restoreDialog'),
        Semantics(
          identifier: 'customersList.card.${customerId}',
          child: Semantics(
            identifier: 'newOrder.step1',
            child: Semantics(
              semanticsIdentifier: _identifier('body'),
              child: const SizedBox(),
            ),
          ),
        ),
      ],
    );
  }
}
DART

flow c3 config.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "ignorado.no.config"
YAML

flow c3 f24_home.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "newOrder.step1"
- tapOn: "Mudar para modo de entrada"
- tapOn:
    id: "Inserir data"
- tapOn:
    id: "customersList.card.${CUSTOMER_ID}"
- tapOn:
    id: 'customersList\.card\..*'
- tapOn:
    id: "${SOMENTE_VARIAVEL}"
- assertVisible:
    id: "dialog.restoreDialog.close"
- assertVisible:
    id: "settings.messages.SERVICE_ORDER_CREATED.body"
YAML

OUT3="$TMP/c3.out"
bash "$IDX" --front-dir "$TMP/c3" --flows-dir "$TMP/c3/flows" --check-flows >"$OUT3" 2>&1
check "Caso 3: --check-flows exit 0" "0" "$?"
check_has "Caso 3: resumo conta seletores auditados" "5 seletor(es) \`id:\` auditado(s)" "$OUT3"
check_has "Caso 3: variável pura é ignorada" "1 variável pura ignorada" "$OUT3"
check_has "Caso 3: rótulo sem namespace é ignorado" "1 rótulo sem namespace ignorado" "$OUT3"
if grep -qF "ignorado.no.config" "$OUT3"; then
  echo "FAIL Caso 3: config.yaml foi auditado"
  fails=$((fails + 1))
else
  echo "ok   Caso 3: config.yaml não é auditado"
fi

# --- Caso 4: --check-flows falha com id órfão --------------------------------------
mkdir -p "$TMP/c4"
cp -R "$TMP/c3/lib" "$TMP/c4/lib"
flow c4 f24_orfao.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "newOrder.step1"
- tapOn:
    id: "nao.existe.aqui"
- tapOn:
    id: "customerDetail.typo"
YAML

OUT4="$TMP/c4.out"
bash "$IDX" --front-dir "$TMP/c4" --flows-dir "$TMP/c4/flows" --check-flows >"$OUT4" 2>&1
check "Caso 4: --check-flows exit 1" "1" "$?"
check_has "Caso 4: cita flow:linha + id órfão" \
  "FAIL flows/f24_orfao.yaml:6: id 'nao.existe.aqui' não encontrado em $TMP/c4" "$OUT4"
check_has "Caso 4: lista todos os órfãos" "FAIL flows/f24_orfao.yaml:8: id 'customerDetail.typo'" "$OUT4"
check_has "Caso 4: resumo marca FAIL" "FAIL: 3 seletor(es)" "$OUT4"

# --- Caso 5: sem `lib/` no front é erro de uso, não silêncio -----------------------
mkdir -p "$TMP/c5"
bash "$IDX" --front-dir "$TMP/c5" >"$TMP/c5.out" 2>&1
check "Caso 5: front sem lib/ falha (exit 2)" "2" "$?"
check_has "Caso 5: mensagem orienta --front-dir" "nenhum .dart em" "$TMP/c5.out"

# --- Caso 6: composição escopada por widget (sem produto cartesiano global) --------
front c6 widgets/my_dropdown.dart <<'DART'
class MyDropdown<T> extends StatefulWidget {
  final String? semanticsIdentifier;
  const MyDropdown({this.semanticsIdentifier});
}
class _MyDropdownState<T> extends State<MyDropdown<T>> {
  String? _optionIdentifier(T item) {
    final identifier = widget.semanticsIdentifier;
    if (identifier == null) return null;
    return '$identifier.$item';
  }
}
DART

front c6 widgets/ws_primary_button.dart <<'DART'
class WsPrimaryButton extends StatelessWidget {
  final String? semanticsIdentifier;
  const WsPrimaryButton({this.semanticsIdentifier});
}
DART

front c6 pages/screen.dart <<'DART'
class Screen extends StatelessWidget {
  Widget build(context) => Column(children: [
    const MyDropdown<String>(semanticsIdentifier: 'order.category'),
    const WsPrimaryButton(semanticsIdentifier: 'customerDetail.edit'),
    Semantics(identifier: 'bootstrapError.retry'),
    Semantics(identifier: 'customersList.card.${customerId}'),
  ]);
}
DART

flow c6 f24_scoped_ok.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "order.category.service"
- tapOn:
    id: "customerDetail.edit"
- tapOn:
    id: "bootstrapError.retry"
- tapOn:
    id: "customersList.card.${output.customerId}"
YAML

OUT6_OK="$TMP/c6_ok.out"
bash "$IDX" --front-dir "$TMP/c6" --flows-dir "$TMP/c6/flows" --check-flows >"$OUT6_OK" 2>&1
check "Caso 6a: dropdown + botão + terminal + \${output.var} passam" "0" "$?"

flow c6 f24_scoped_fail.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "customerDetail.edit.naoExiste"
- tapOn:
    id: "bootstrapError.retry.naoExiste"
- tapOn:
    id: "bad.[unclosed"
YAML

OUT6_FAIL="$TMP/c6_fail.out"
bash "$IDX" --front-dir "$TMP/c6" --flows-dir "$TMP/c6/flows" --check-flows >"$OUT6_FAIL" 2>&1
check "Caso 6b: botão/terminal com sufixo inexistente e regex quebrada falham" "1" "$?"
check_has "Caso 6b: rejeita <botao>.naoExiste" "id 'customerDetail.edit.naoExiste'" "$OUT6_FAIL"
check_has "Caso 6b: rejeita <terminal>.naoExiste" "id 'bootstrapError.retry.naoExiste'" "$OUT6_FAIL"
check_has "Caso 6b: trata regex inválida como missing" "id 'bad.[unclosed'" "$OUT6_FAIL"
if grep -q "Traceback" "$OUT6_FAIL"; then
  echo "FAIL Caso 6b: regex inválida gerou Traceback"
  fails=$((fails + 1))
else
  echo "ok   Caso 6b: regex inválida sem Traceback"
fi

# --- Caso 7: helper local não vaza entre arquivos Dart -----------------------------
front c7 a_first.dart <<'DART'
class A {
  String _identifier(String el) => 'onlyA.$el';
  void f() { Semantics(identifier: _identifier('ok')); }
}
DART
front c7 b_second.dart <<'DART'
class B {
  void f() { Semantics(identifier: _identifier('leaked')); }
}
DART
OUT7="$TMP/c7.out"
bash "$IDX" --front-dir "$TMP/c7" >"$OUT7" 2>&1
check "Caso 7: indexação exit 0" "0" "$?"
check_has "Caso 7: resolve helper no próprio arquivo" "onlyA.ok" "$OUT7"
if grep -qF "onlyA.leaked" "$OUT7"; then
  echo "FAIL Caso 7: helper _identifier vazou de a_first.dart para b_second.dart"
  fails=$((fails + 1))
else
  echo "ok   Caso 7: helper local isolado ao arquivo"
fi

# --- Caso 8: prefixo carregado por um objeto até o diálogo -------------------------
front c8 dialog.dart <<'DART'
class SimilarDialog extends StatelessWidget {
  final String semanticsPrefix;
  static Future<void> show(BuildContext context, {required String semanticsPrefix}) async {}
  Widget build(BuildContext context) => Column(children: [
    Semantics(identifier: '$semanticsPrefix.createAnyway'),
    Card(semanticsIdentifier: '$semanticsPrefix.option.${option.id}'),
  ]);
}
DART
front c8 field.dart <<'DART'
class Check<T> {
  final String dialogSemanticsPrefix;
}
class Other {
  final String dialogSemanticsPrefix;
}
class Field<T> extends StatefulWidget {
  final Check<T>? duplicateCheck;
}
class _FieldState<T> extends State<Field<T>> {
  void create() {
    final check = widget.duplicateCheck;
    SimilarDialog.show(context, semanticsPrefix: check.dialogSemanticsPrefix);
  }
}
DART
front c8 page.dart <<'DART'
class Page extends StatelessWidget {
  Widget build(BuildContext context) => Column(children: [
    Field(duplicateCheck: Check(dialogSemanticsPrefix: 'page.similar')),
    Use(Other(dialogSemanticsPrefix: 'page.other')),
  ]);
}
DART
flow c8 ok.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "page.similar.option.${ID}"
- tapOn:
    id: "page.similar.createAnyway"
YAML
OUT8_OK="$TMP/c8_ok.out"
bash "$IDX" --front-dir "$TMP/c8" --flows-dir "$TMP/c8/flows" --check-flows >"$OUT8_OK" 2>&1
check "Caso 8a: segue o prefixo do objeto até o diálogo" "0" "$?"
flow c8 fail.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "page.similar.naoExiste"
- tapOn:
    id: "page.similar.option.${ID}.naoExiste"
- tapOn:
    id: "page.other.createAnyway"
YAML
OUT8_FAIL="$TMP/c8_fail.out"
bash "$IDX" --front-dir "$TMP/c8" --flows-dir "$TMP/c8/flows" --check-flows >"$OUT8_FAIL" 2>&1
check "Caso 8b: seletor inventado falha" "1" "$?"
check_has "Caso 8b: rejeita sufixo inventado" "id 'page.similar.naoExiste'" "$OUT8_FAIL"
check_has "Caso 8b: rejeita sufixo após a opção" "id 'page.similar.option.\${ID}.naoExiste'" "$OUT8_FAIL"
check_has "Caso 8b: campo homônimo de outra classe não vale" "id 'page.other.createAnyway'" "$OUT8_FAIL"

# --- Caso 9: prefixo de fora de widget só expande onde o valor chega ----------------
# `const _prefix = '...'` no topo do arquivo (fora de qualquer widget): compõe no próprio
# arquivo e nos widgets que RECEBEM o valor por argumento — nunca com os sufixos de
# qualquer outro widget do front (o bug dos ids inventados `photos.option.<id>`).
front c9 widgets/ws_photo_grid.dart <<'DART'
class WsPhotoGrid extends StatelessWidget {
  final String semanticsPrefix;
  const WsPhotoGrid({required this.semanticsPrefix});
  Widget build(BuildContext context) => Semantics(
    identifier: '$semanticsPrefix.photo.${photo.id}',
  );
}
DART

front c9 widgets/ws_photo_viewer.dart <<'DART'
class WsPhotoViewer extends StatelessWidget {
  final String semanticsPrefix;
  const WsPhotoViewer({required this.semanticsPrefix});
  Widget build(BuildContext context) => Semantics(
    identifier: '$semanticsPrefix.close',
  );
}
DART

front c9 widgets/similar_dialog.dart <<'DART'
class SimilarDialog extends StatelessWidget {
  final String semanticsPrefix;
  const SimilarDialog({required this.semanticsPrefix});
  Widget build(BuildContext context) => Column(children: [
    Semantics(identifier: '$semanticsPrefix.createAnyway'),
    Semantics(identifier: '$semanticsPrefix.option.${option.id}'),
  ]);
}
DART

front c9 pages/photos_page.dart <<'DART'
const _prefix = 'orderDetails.photos';

class PhotosPage extends StatelessWidget {
  Widget build(BuildContext context) => Column(children: [
    Semantics(identifier: '$_prefix.counter'),
    Semantics(identifier: '$_prefix.card.${card.id}'),
    WsPhotoGrid(semanticsPrefix: _prefix),
    WsPhotoViewer(semanticsPrefix: '$_prefix.viewer'),
  ]);
}
DART

front c9 pages/capture_sheet.dart <<'DART'
const _prefix = 'orderDetails.photos.sheet';

class CaptureSheet extends StatelessWidget {
  Widget build(BuildContext context) => Semantics(identifier: '$_prefix.camera');
}
DART

flow c9 ok.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "orderDetails.photos.photo.${PHOTO_ID}"
- tapOn:
    id: "orderDetails.photos.counter"
- tapOn:
    id: "orderDetails.photos.card.${CARD_ID}"
- tapOn:
    id: "orderDetails.photos.viewer.close"
- tapOn:
    id: "orderDetails.photos.sheet.camera"
YAML
OUT9_OK="$TMP/c9_ok.out"
bash "$IDX" --front-dir "$TMP/c9" --flows-dir "$TMP/c9/flows" --check-flows >"$OUT9_OK" 2>&1
check "Caso 9a: ids realmente compostos expandem" "0" "$?"

flow c9 fail.yaml <<'YAML'
appId: com.example.app
---
- tapOn:
    id: "orderDetails.photos.option.${OPTION_ID}"
- tapOn:
    id: "orderDetails.photos.createAnyway"
- tapOn:
    id: "orderDetails.photos.sheet.photo.${PHOTO_ID}"
- tapOn:
    id: "orderDetails.photos.sheet.viewer.close"
YAML
OUT9_FAIL="$TMP/c9_fail.out"
bash "$IDX" --front-dir "$TMP/c9" --flows-dir "$TMP/c9/flows" --check-flows >"$OUT9_FAIL" 2>&1
check "Caso 9b: sufixo de outro widget não combina com o prefixo" "1" "$?"
check_has "Caso 9b: rejeita sufixo dinâmico de outro widget" \
  "id 'orderDetails.photos.option.\${OPTION_ID}'" "$OUT9_FAIL"
check_has "Caso 9b: rejeita sufixo estático de outro widget" \
  "id 'orderDetails.photos.createAnyway'" "$OUT9_FAIL"
check_has "Caso 9b: rejeita grade do prefixo de outro arquivo" \
  "id 'orderDetails.photos.sheet.photo.\${PHOTO_ID}'" "$OUT9_FAIL"
check_has "Caso 9b: rejeita viewer derivado de outro arquivo" \
  "id 'orderDetails.photos.sheet.viewer.close'" "$OUT9_FAIL"

if (( fails > 0 )); then
  echo "test-semantics-index.sh: $fails falha(s)"
  exit 1
fi
echo "test-semantics-index.sh: OK"
