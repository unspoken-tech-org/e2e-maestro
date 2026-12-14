#!/usr/bin/env bash
# Testes do mapeamento de impacto -> grupos do run-suite.sh (e2e-impactado.sh, WORKS-66).
#
# Determinístico e offline: `--files` cobre o mapeamento caminho -> grupo (front, API e
# e2e-maestro) e repos git sintéticos em diretório temporário cobrem o caminho real de
# `git diff` (front, API e identifiers de Semantics). Não toca na stack: nenhum
# db/api/proxy/web/flow é executado. Roda no check-e2e.sh (check 4h) e standalone.
#
# Uso: bash e2e-maestro/scripts/test-e2e-impactado.sh
set -uo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMPACT="$E2E_ROOT/scripts/e2e-impactado.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/e2e-impactado-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fails=0
check() { # <descrição> <esperado> <obtido>
  if [[ "$2" == "$3" ]]; then
    echo "ok   $1 ($3)"
  else
    echo "FAIL $1: esperado '$2', obtido '$3'"
    fails=$((fails + 1))
  fi
}
check_rc() { # <descrição> <rc-esperado> <rc-obtido>
  if [[ "$2" == "$3" ]]; then
    echo "ok   $1 (rc=$3)"
  else
    echo "FAIL $1: esperado rc=$2, obtido rc=$3"
    fails=$((fails + 1))
  fi
}
check_contains() { # <descrição> <trecho> <texto>
  if grep -qF -- "$2" <<<"$3"; then
    echo "ok   $1"
  else
    echo "FAIL $1: '$2' ausente na saída:"
    printf '%s\n' "$3" | sed 's/^/     | /'
    fails=$((fails + 1))
  fi
}

# Saída só de stdout (avisos vão para stderr) e sempre rc=0 em --groups-only.
only() { bash "$IMPACT" --groups-only "$@" 2>/dev/null; }
files_only() { only --files "$1"; }
N_FULL="base A1 A2 B C D1 D2 E F G cnpj cat f2 ocom ocomoff"
N_NONE="smoke"

echo "1) --files: mapeamento do flutter-workshop-front"
check "nova OS -> A1 A2 cat" "A1 A2 cat" "$(files_only 'lib/pages/service_orders/new_order/new_order_page.dart')"
check "detalhe da OS -> B C D1 D2" "B C D1 D2" "$(files_only 'lib/pages/service_orders/details/service_order_details_page.dart')"
check "fotos da OS (página) -> detalhe da OS + f2" "B C D1 D2 f2" \
  "$(files_only 'lib/pages/service_orders/details/photos/order_photos_section.dart')"
check "captura de fotos (sheet) -> detalhe da OS + f2" "B C D1 D2 f2" \
  "$(files_only 'lib/pages/service_orders/details/photos/capture/photo_capture_sheet.dart')"
check "grade de fotos do design system -> f2" "f2" \
  "$(files_only 'lib/widgets/design_system/ws_photo_grid.dart')"
check "visualizador de fotos do design system -> f2" "f2" \
  "$(files_only 'lib/widgets/design_system/ws_photo_viewer.dart')"
check "modelo da foto da OS -> f2" "f2" \
  "$(files_only 'lib/models/service_order_photo/service_order_photo.dart')"
check "repositório da foto da OS -> f2" "f2" \
  "$(files_only 'lib/repositories/service_order_photo/service_order_photo_repository.dart')"
check "serviço da foto da OS -> f2" "f2" \
  "$(files_only 'lib/services/service_order_photo/service_order_photo_service.dart')"
check "lista de OS -> F" "F" "$(files_only 'lib/pages/service_orders/list/service_orders_list_page.dart')"
check "home -> F ocom" "F ocom" "$(files_only 'lib/pages/home/controllers/home_controller.dart')"
check "settings -> base" "base" "$(files_only 'lib/pages/settings/settings_page.dart')"
check "settings/messages -> ocom ocomoff" "ocom ocomoff" "$(files_only 'lib/pages/settings/messages/messages_page.dart')"
check "cadastro de cliente -> base A1 cnpj" "base A1 cnpj" "$(files_only 'lib/pages/customers/customer_register/customer_register_page.dart')"
check "lista de clientes -> base E F cnpj" "base E F cnpj" "$(files_only 'lib/pages/customers/all_customers/all_customers_page.dart')"
check "aparelhos do cliente -> A1 A2 E" "A1 A2 E" "$(files_only 'lib/pages/customer_devices/duplicates/duplicates_page.dart')"
check "service_order (serviço) -> A1 A2 B C D1 D2 F cat" "A1 A2 B C D1 D2 F cat" "$(files_only 'lib/services/service_order/service_order_service.dart')"
check "pagamentos (serviço) -> B C D1 D2" "B C D1 D2" "$(files_only 'lib/services/payment/payment_service.dart')"
check "contatos (serviço) -> base A1 A2 D1 D2" "base A1 A2 D1 D2" "$(files_only 'lib/services/customer_contact/customer_contact_service.dart')"
check "whatsapp (serviço) -> ocom ocomoff" "ocom ocomoff" "$(files_only 'lib/services/whatsapp/whatsapp_service.dart')"
check "catálogo de marcas -> A1 A2 E F cat" "A1 A2 E F cat" "$(files_only 'lib/models/device_brand/device_brand.dart')"
check "teste unitário do front -> sem impacto" "$N_NONE" "$(files_only 'test/pages/settings/settings_page_test.dart')"
check "lib/core (transversal) -> matriz completa" "$N_FULL" "$(files_only 'lib/core/http/http_client.dart')"
check "lib/main.dart -> matriz completa" "$N_FULL" "$(files_only 'lib/main.dart')"
check "pubspec.yaml -> matriz completa" "$N_FULL" "$(files_only 'pubspec.yaml')"
check "lib/services/auth (login) -> matriz completa" "$N_FULL" "$(files_only 'lib/services/auth/auth_service.dart')"

echo "2) --files: mapeamento do workshop_rest_api"
API=apps/api/src/main/java/com/tproject/workshop
check "ServiceOrderService -> A1 A2 B C D1 D2 F cat" "A1 A2 B C D1 D2 F cat" "$(files_only "$API/service/ServiceOrderService.java")"
check "CustomerService -> base E cnpj" "base E cnpj" "$(files_only "$API/service/CustomerService.java")"
check "CustomerContactService -> base A1 A2 D1 D2" "base A1 A2 D1 D2" "$(files_only "$API/service/CustomerContactService.java")"
check "NotificationTemplateService -> ocom ocomoff" "ocom ocomoff" "$(files_only "$API/service/NotificationTemplateService.java")"
check "ServiceOrderPhotoService -> f2 + grupos da OS" "A1 A2 B C D1 D2 F cat f2" \
  "$(files_only "$API/service/ServiceOrderPhotoService.java")"
check "ServiceOrderPhotoController -> f2 + grupos da OS" "A1 A2 B C D1 D2 F cat f2" \
  "$(files_only "$API/controller/ServiceOrderPhotoController.java")"
check "model ServiceOrderPhoto -> f2 + grupos da OS" "A1 A2 B C D1 D2 F cat f2" \
  "$(files_only "$API/model/ServiceOrderPhoto.java")"
check "dto de intenção de upload (*Photo*) -> f2 + grupos da OS" "A1 A2 B C D1 D2 F cat f2" \
  "$(files_only "$API/dto/photo/PhotoUploadIntent.java")"
check "WhatsApp provider (notification) -> ocom ocomoff" "ocom ocomoff" "$(files_only "$API/notification/whatsapp/WahaWhatsAppNotificationProvider.java")"
check "DeviceStatisticsController -> F ocom" "F ocom" "$(files_only "$API/controller/DeviceStatisticsController.java")"
check "migration -> matriz completa" "$N_FULL" "$(files_only 'apps/api/src/main/resources/db/migration/postgresql/V27__x.sql')"
check "db/migration (forma curta) -> matriz completa" "$N_FULL" "$(files_only 'db/migration/V27__x.sql')"
check "build.gradle -> matriz completa" "$N_FULL" "$(files_only 'apps/api/build.gradle')"
check "config/security -> matriz completa" "$N_FULL" "$(files_only "$API/config/security/SecurityConfig.java")"
check "java desconhecido -> matriz completa" "$N_FULL" "$(files_only "$API/service/GenericoNovoService.java")"
check "teste JUnit da API -> sem impacto" "$N_NONE" "$(files_only 'apps/api/src/test/java/com/tproject/workshop/service/ServiceOrderServiceTest.java')"

echo "3) --files: mapeamento do e2e-maestro"
check "flow do lote A -> A1" "A1" "$(files_only 'flows/f24_new_order_atomic.yaml')"
check "flow de garantia -> C" "C" "$(files_only 'flows/f24_deliver_confirm_warranty.yaml')"
check "flow de CNPJ -> cnpj" "cnpj" "$(files_only 'flows/f25_customer_cnpj.yaml')"
check "flow do catálogo -> cat" "cat" "$(files_only 'flows/f28_catalog_model_other_type.yaml')"
check "flow do ocom -> ocom" "ocom" "$(files_only 'flows/f26_templates_notificacoes.yaml')"
check "faults -> G" "G" "$(files_only 'flows/faults/sad_proxy_502_boot.yaml')"
check "flow fora da matriz -> sem impacto" "$N_NONE" "$(files_only 'flows/auth/sad_auth_setup.yaml')"
check "known-failures.tsv -> sem impacto" "$N_NONE" "$(files_only 'flows/known-failures.tsv')"
check "docs -> sem impacto" "$N_NONE" "$(files_only 'docs/performance-plan.md')"
check "scripts/lib.sh -> matriz completa" "$N_FULL" "$(files_only 'scripts/lib.sh')"
check "run-suite.sh -> matriz completa" "$N_FULL" "$(files_only 'scripts/run-suite.sh')"
check "seed de cenário -> matriz completa" "$N_FULL" "$(files_only 'db/scenarios/onda2_lote_a.sh')"
check "flows/config.yaml -> matriz completa" "$N_FULL" "$(files_only 'flows/config.yaml')"

echo "4) união determinística, dedupe e prefixo do workspace"
check "dois arquivos do front" "A1 A2 F cat" \
  "$(only --files 'lib/pages/service_orders/list/a.dart,lib/pages/service_orders/new_order/b.dart')"
check "duplicata não muda a saída" "F" "$(only --files 'lib/pages/service_orders/list/a.dart lib/pages/service_orders/list/b.dart')"
check "transversal vence a união" "$N_FULL" "$(only --files 'lib/services/whatsapp/x.dart lib/core/y.dart')"
check "prefixo flutter-workshop-front/" "F" "$(files_only 'flutter-workshop-front/lib/pages/service_orders/list/x.dart')"
check "prefixo workshop_rest_api/" "base E cnpj" "$(files_only 'workshop_rest_api/apps/api/src/main/java/com/tproject/workshop/service/CustomerService.java')"
check "prefixo e2e-maestro/" "A1" "$(files_only 'e2e-maestro/flows/f24_new_order_atomic.yaml')"
check "stdin (--files -)" "A1 A2 F cat" \
  "$(printf 'lib/pages/service_orders/list/a.dart\nlib/pages/service_orders/new_order/b.dart\n' \
    | bash "$IMPACT" --groups-only --files - 2>/dev/null)"
check "--files vazio -> fallback de sanidade" "$N_NONE" "$(only --files '')"

echo "5) tokens aceitos pelo run-suite.sh: válidos, sem duplicata e em ordem canônica"
LIST_LINE="$(bash "$E2E_ROOT/scripts/run-suite.sh" --list 2>/dev/null | head -1)"
LIST_GROUPS="${LIST_LINE#Grupos: }"
check_contains "run-suite.sh --list disponível" "base A1 A2" "$LIST_GROUPS"
check_tokens() { # <descrição> <saída>
  local desc="$1" out="$2" t g idx prev=0 seen=" "
  if [[ -z "${out// /}" ]]; then
    echo "FAIL $desc: saída vazia ($N_NONE era o esperado)"
    fails=$((fails + 1)); return
  fi
  for t in $out; do
    if [[ " $LIST_GROUPS " != *" $t "* ]]; then
      echo "FAIL $desc: token inválido para o run-suite.sh: '$t'"
      fails=$((fails + 1)); return
    fi
    if [[ "$seen" == *" $t "* ]]; then
      echo "FAIL $desc: token duplicado: '$t'"
      fails=$((fails + 1)); return
    fi
    seen+="$t "
    idx=0
    for g in $LIST_GROUPS; do
      idx=$((idx + 1))
      [[ "$g" == "$t" ]] && break
    done
    if (( idx <= prev )); then
      echo "FAIL $desc: fora da ordem canônica do run-suite.sh ('$t' depois de outro grupo mais à direita)"
      fails=$((fails + 1)); return
    fi
    prev=$idx
  done
  echo "ok   $desc ($out)"
}
for out in "$N_FULL" "$(only --files 'lib/pages/service_orders/details/x.dart')" \
           "$(only --files 'lib/pages/home/x.dart')" "$(only --files 'flows/subflows/boot_home.yaml')" \
           "$(only --files 'flows/f24_customer_register_secondary_phones.yaml')"; do
  check_tokens "tokens de '$(echo "$out" | cut -c1-28)...'" "$out"
done

echo "6) repos git sintéticos: diff do front, da API e identifiers de Semantics"
mk_repo() { # <dir>
  mkdir -p "$1"
  git -C "$1" init -q
  git -C "$1" config user.email "test@example.com"
  git -C "$1" config user.name "Teste"
}
commit_all() { # <dir> <mensagem>
  git -C "$1" add -A >/dev/null
  git -C "$1" commit -qm "$2" >/dev/null
}

FRONT="$TMP/front"
mk_repo "$FRONT"
mkdir -p "$FRONT/lib/pages/service_orders/list" "$FRONT/lib/pages/service_orders/new_order" "$FRONT/lib/core"
printf 'void main() {}\n' >"$FRONT/lib/main.dart"
printf '// lista\n' >"$FRONT/lib/pages/service_orders/list/page.dart"
printf '// nova OS\n' >"$FRONT/lib/pages/service_orders/new_order/page.dart"
printf '// core\n' >"$FRONT/lib/core/dio.dart"
commit_all "$FRONT" "base"
printf '// lista alterada\n' >"$FRONT/lib/pages/service_orders/list/page.dart"
commit_all "$FRONT" "feat: lista"
check "diff do front (lista) -> F" "F" \
  "$(bash "$IMPACT" --range HEAD~1..HEAD --front "$FRONT" --groups-only 2>/dev/null)"
printf '// core alterado\n' >"$FRONT/lib/core/dio.dart"
commit_all "$FRONT" "feat: core"
check "diff do front (lib/core) -> matriz completa" "$N_FULL" \
  "$(bash "$IMPACT" --range HEAD~1..HEAD --front "$FRONT" --groups-only 2>/dev/null)"
check "diff posicional (retrocompatível) -> matriz completa" "$N_FULL" \
  "$(bash "$IMPACT" HEAD~1..HEAD "$FRONT" --groups-only 2>/dev/null)"

API_REPO="$TMP/api"
mk_repo "$API_REPO"
mkdir -p "$API_REPO/apps/api/src/main/java/com/tproject/workshop/service" \
         "$API_REPO/apps/api/src/main/java/com/tproject/workshop/controller"
printf 'class CustomerService {}\n' >"$API_REPO/apps/api/src/main/java/com/tproject/workshop/service/CustomerService.java"
printf 'class CustomerController {}\n' >"$API_REPO/apps/api/src/main/java/com/tproject/workshop/controller/CustomerController.java"
commit_all "$API_REPO" "base"
printf 'class CustomerService { int v = 2; }\n' >"$API_REPO/apps/api/src/main/java/com/tproject/workshop/service/CustomerService.java"
commit_all "$API_REPO" "feat: customer"
check "diff da API (CustomerService) -> base E cnpj" "base E cnpj" \
  "$(bash "$IMPACT" --range HEAD~1..HEAD --front - --api "$API_REPO" --groups-only 2>/dev/null)"
check "--api-range vence o --range" "base E cnpj" \
  "$(bash "$IMPACT" --range nosuch..HEAD --front - --api "$API_REPO" --api-range HEAD~1..HEAD --groups-only 2>/dev/null)"
printf 'class CustomerService { int v = 3; }\n' >"$API_REPO/apps/api/src/main/java/com/tproject/workshop/service/CustomerService.java"
commit_all "$API_REPO" "feat: customer 2"
check "diff da API sem mudança do front" "base E cnpj" \
  "$(bash "$IMPACT" --range HEAD~2..HEAD --front - --api "$API_REPO" --groups-only 2>/dev/null)"

# Identifier de Semantics removido: paymentDialog.submit é usado por flows de D1 e D2.
# O arquivo vive em lib/pages/service_orders/list (=> F): os grupos D1 D2 da saída só
# podem vir do identifier, o que prova o caminho `identifier -> flow -> grupo`.
SEM="$TMP/front-sem"
mk_repo "$SEM"
mkdir -p "$SEM/lib/pages/service_orders/list"
printf 'void main() {}\n' >"$SEM/lib/main.dart"
cat >"$SEM/lib/pages/service_orders/list/payment_dialog.dart" <<'DART'
Widget paymentSubmit() {
  return Semantics(
    identifier: 'paymentDialog.submit',
    child: const SizedBox(),
  );
}
DART
commit_all "$SEM" "base"
printf 'void main() {}\n' >"$SEM/lib/pages/service_orders/list/payment_dialog.dart"
commit_all "$SEM" "feat: remove identifier"
check "Semantics removido -> grupos dos flows que o usam" "D1 D2 F" \
  "$(bash "$IMPACT" --range HEAD~1..HEAD --front "$SEM" --groups-only 2>/dev/null)"
OUT_LEGACY="$(bash "$IMPACT" HEAD~1..HEAD "$SEM" 2>&1)"
rc=$?
check_rc "modo legado com flow afetado -> exit 1" "1" "$rc"
check_contains "modo legado lista o identifier" "paymentDialog.submit" "$OUT_LEGACY"
check_contains "modo legado lista o flow" "flows/f24_closed_payment_add.yaml" "$OUT_LEGACY"
check "--groups mostra o identifier e os grupos" "Grupos recomendados: D1 D2 F" \
  "$(bash "$IMPACT" --range HEAD~1..HEAD --front "$SEM" --groups 2>/dev/null | tail -2 | head -1)"

printf 'void main() { /* sem identifier */ }\n' >"$SEM/lib/pages/service_orders/list/payment_dialog.dart"
commit_all "$SEM" "chore: sem identifier"
OUT_LEGACY="$(bash "$IMPACT" HEAD~1..HEAD "$SEM" 2>&1)"
rc=$?
check_rc "modo legado sem impacto -> exit 0" "0" "$rc"
check_contains "modo legado sem impacto avisa" "nenhum identifier de Semantics" "$OUT_LEGACY"
check "--groups sem identifier ainda recomenda grupos" "Grupos recomendados: F" \
  "$(bash "$IMPACT" --range HEAD~1..HEAD --front "$SEM" --groups 2>/dev/null | tail -2 | head -1)"

echo "7) --groups: formato do relatório e comando pronto"
OUT_GROUPS="$(bash "$IMPACT" --files 'lib/pages/service_orders/list/x.dart' --groups 2>&1)"
check_contains "--groups conta os arquivos" "Arquivos alterados analisados: 1" "$OUT_GROUPS"
check_contains "--groups lista o caminho mapeado" "lib/pages/service_orders/list/x.dart -> F" "$OUT_GROUPS"
check_contains "--groups imprime a linha de grupos" "Grupos recomendados: F" "$OUT_GROUPS"
check_contains "--groups imprime o comando do run-suite" "bash e2e-maestro/scripts/run-suite.sh F" "$OUT_GROUPS"
check_contains "--groups avisa o fallback sem impacto" "sem impacto em código do app" \
  "$(bash "$IMPACT" --files 'docs/x.md' --groups 2>&1)"
OUT_ONLY="$(only --files 'lib/core/x.dart')"
check "--groups-only não tem ruído além dos grupos" "$N_FULL" "$OUT_ONLY"
if [[ "$(wc -l <<<"$OUT_ONLY")" -eq 1 ]]; then
  echo "ok   --groups-only imprime uma única linha"
else
  echo "FAIL --groups-only imprime mais de uma linha"
  fails=$((fails + 1))
fi

echo "7b) regressões de revisão: model transversal, deviceStatistics camelCase, enums"
check "workshop/model/RefreshToken.java -> matriz completa" "$N_FULL" \
  "$(only --files 'apps/api/src/main/java/com/tproject/workshop/model/RefreshToken.java')"
check "workshop/model/Role.java -> matriz completa" "$N_FULL" \
  "$(only --files 'apps/api/src/main/java/com/tproject/workshop/model/Role.java')"
check "workshop/model/ApiKey.java -> matriz completa" "$N_FULL" \
  "$(only --files 'apps/api/src/main/java/com/tproject/workshop/model/ApiKey.java')"
check "dto/deviceStatistics/StatisticsCountDtoRecord.java -> F ocom" "F ocom" \
  "$(only --files 'apps/api/src/main/java/com/tproject/workshop/dto/deviceStatistics/StatisticsCountDtoRecord.java')"
check "enums/DeviceStatusEnum.java -> matriz completa" "$N_FULL" \
  "$(only --files 'apps/api/src/main/java/com/tproject/workshop/enums/DeviceStatusEnum.java')"

echo "8) erros de uso"
bash "$IMPACT" >/dev/null 2>&1; check_rc "sem argumentos -> 2" "2" "$?"
bash "$IMPACT" --files 'lib/x.dart' >/dev/null 2>&1; check_rc "--files sem --groups -> 2" "2" "$?"
bash "$IMPACT" --api "$API_REPO" --range HEAD~1..HEAD >/dev/null 2>&1; check_rc "--api sem --groups -> 2" "2" "$?"
bash "$IMPACT" --range HEAD --bogus >/dev/null 2>&1; check_rc "flag desconhecida -> 2" "2" "$?"
bash "$IMPACT" --range HEAD --front "$TMP/nao-existe" >/dev/null 2>&1; check_rc "front inexistente no modo legado -> 2" "2" "$?"

if (( fails > 0 )); then
  echo "test-e2e-impactado.sh: $fails falha(s)"
  exit 1
fi
echo "test-e2e-impactado.sh: OK"
