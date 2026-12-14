#!/usr/bin/env bash
# E2E impactado (WORKS-66): mapeia o diff para os grupos do run-suite.sh e lista os
# identifiers de `Semantics` removidos/renomeados no front (flows que ainda os usam).
#
# Uso:
#   bash e2e-maestro/scripts/e2e-impactado.sh <base>..<head> [front_dir]
#   bash e2e-maestro/scripts/e2e-impactado.sh origin/feature/x..HEAD ../flutter-workshop-front
#   bash e2e-maestro/scripts/e2e-impactado.sh --range origin/main..HEAD --api ../workshop_rest_api --groups
#   bash e2e-maestro/scripts/run-suite.sh $(bash e2e-maestro/scripts/e2e-impactado.sh --range origin/main..HEAD --groups-only)
#   git diff --name-only origin/main...HEAD | bash e2e-maestro/scripts/e2e-impactado.sh --files - --groups-only
#
# Flags:
#   --range R         range do diff (vence o posicional); vale para todo repo com range ativo
#   --front DIR       repo do front (default: FRONT_DIR do .env; '-' desliga a análise do front)
#   --api DIR         repo da API (liga a análise do diff da API; exige --groups/--groups-only)
#   --api-range R     range só da API (default: o mesmo de --range)
#   --files LISTA     caminhos já prontos (vírgula ou espaço; '-' lê stdin); dispensa git diff
#   --groups          relatório legado + relatório de caminhos + linha final com os grupos
#   --groups-only     imprime SÓ os grupos (espaço-separados, ordem canônica) para o run-suite.sh
#
# front_dir default: FRONT_DIR do .env. O diff do front considera `identifier: '...'` e
# `semanticsIdentifier: '...'` em lib/**.dart: um id some do diff (linha "-") e não
# reaparece em nenhuma linha "+" nem em lib/ no head. Ids interpolados ('page.card.$id')
# viram o prefixo literal ('page.card.'). É heurístico: rotas, textos e endpoints
# alterados continuam exigindo grep manual em flows/.
#
# Grupos (--groups/--groups-only): caminhos do front (`lib/...`), da API (`apps/api/...`)
# e do próprio e2e-maestro (`flows/...`) são mapeados para `base A1 A2 B C D1 D2 E F G
# cnpj cat f2 ocom ocomoff`. Arquivo transversal (lib/core, pubspec, migrations da API, seeds,
# scripts/ e boot) ou caminho de código desconhecido => matriz completa (fail-safe: nunca
# pular cobertura por dúvida). Docs/README/teste unitário não-app => nenhum grupo, e a
# saída cai no fallback `smoke` (lista vazia em `run-suite.sh $(...)` viraria a matriz
# inteira por acidente). A ordem é sempre a canônica do `run-suite.sh --list`, sem
# duplicatas. A matriz completa continua obrigatória no fechamento do Module na main.
#
# Saída 0 = nenhum flow afetado / análise de grupos concluída; 1 = há flows afetados
# (só no modo legado, sem --groups/--groups-only); 2 = erro de uso.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0" >&2
  exit 2
}

# --- ordem canônica dos grupos (mesma do `run-suite.sh --list`) -------------------
CANON_GROUPS=(base A1 A2 B C D1 D2 E F G cnpj cat f2 ocom ocomoff)
# Matriz completa = default do run-suite.sh (inclui `G`, os faults do proxy).
FULL_MATRIX="base A1 A2 B C D1 D2 E F G cnpj cat f2 ocom ocomoff"
# Fallback quando nada de código do app mudou (docs/README/teste unitário).
NO_IMPACT_GROUPS="smoke"

# Conjuntos por área (ordem canônica; a saída reordena de qualquer jeito).
G_ORDER_NEW="A1 A2 cat"            # nova OS, busca de aparelho/cliente na criação
G_ORDER_DETAIL="B C D1 D2"         # detalhe da OS: revisão, entrega/garantia, encerradas
G_ORDER_ALL="A1 A2 B C D1 D2 F cat" # service_order inteiro (serviço/contrato/entidade)
G_CUSTOMER="base E cnpj"           # clientes, notas, duplicados/merge, CNPJ/gênero
G_CONTACT="base A1 A2 D1 D2"       # contatos/telefones secundários
G_DEVICE="A1 A2 E"                 # aparelhos/duplicidade física
G_CATALOG="A1 A2 E F cat"          # marcas/modelos/tipos/cores/técnicos (formulários, filtros)
G_PAYMENT="B C D1 D2"              # pagamentos (revisão, entrega, OS encerrada)
G_WHATSAPP="ocom ocomoff"          # WhatsApp/templates/notificações automáticas
G_LIST="F"                         # lista de OS, filtros, busca, dashboard
G_HOME="F ocom"                    # home: dashboard + alertas operacionais
G_FAULTS="G"                       # proxy/faults

# --- estado ----------------------------------------------------------------------
declare -A GROUP_SET=()   # grupos recomendados
FULL_FLAG=0               # 1 = matriz completa (primeiro motivo em FULL_REASON)
FULL_REASON=""
declare -A SEEN_PATH=()   # caminhos já contabilizados (dedupe)
PATHS_LABELED=()          # "<origem> <caminho> -> <grupos>" para o relatório
CHANGED_N=0

add_groups() { # <lista de grupos | ALL>
  local g
  for g in $1; do
    if [[ "$g" == "ALL" ]]; then
      FULL_FLAG=1
    else
      GROUP_SET["$g"]=1
    fi
  done
}

# --- flow -> grupo (fonte da verdade: run-suite.sh) -------------------------------
declare -A FLOW2GROUP=()
FLOW2GROUP_READY=0
load_flow_groups() {
  (( FLOW2GROUP_READY )) && return 0
  FLOW2GROUP_READY=1
  local out f g
  out="$(RUN_SUITE_SOURCE_ONLY=1 bash -c '
    source "$1" >/dev/null 2>&1
    for g in base A1 A2 B C D1 D2 E F G cnpj cat f2 ocom ocomoff; do
      for f in $(group_flows "$g"); do printf "%s\t%s\n" "$f" "$g"; done
    done' _ "$E2E_ROOT/scripts/run-suite.sh" 2>/dev/null)" || true
  while IFS=$'\t' read -r f g; do
    [[ -n "$f" && -n "$g" ]] || continue
    FLOW2GROUP["$f"]="${FLOW2GROUP[$f]:-}${FLOW2GROUP[$f]:+ }$g"
  done <<<"$out"
}

# Flows (basename) que citam <nome> em flows/ — resolve `subflows/` compartilhados.
subflow_includes() {
  local name="$1"
  grep -rlF -- "$name" "$E2E_ROOT/flows" 2>/dev/null | sed 's|.*/||' | sort -u || true
}

# Grupos dos flows de e2e-maestro afetados por um caminho `flows/...` (transitivo,
# porque um subflow pode incluir outro). Flow fora da matriz => nenhum grupo.
flow_groups() { # <caminho relativo ao e2e-maestro>
  load_flow_groups
  local frontier name next seen=" " round
  frontier="${1##*/}"
  for round in 1 2 3; do
    next=""
    for name in $frontier; do
      case "$seen" in *" $name "*) continue ;; esac
      seen+="$name "
      if [[ -n "${FLOW2GROUP[$name]:-}" ]]; then
        printf '%s\n' "${FLOW2GROUP[$name]}"
        continue
      fi
      next+="$(subflow_includes "$name") "
    done
    [[ -n "${next// /}" ]] || break
    frontier="$next"
  done
}

# --- caminho -> grupos (front e e2e-maestro) --------------------------------------
# `ALL` = matriz completa, vazio = nenhum grupo (doc/config). A ordem das regras
# importa: o primeiro match vence (`*` casa com `/` no `case` do bash).
map_path() { # <caminho normalizado>
  case "$1" in
    # ===== e2e-maestro =====
    flows/config.yaml) echo ALL ;;
    flows/known-failures.tsv) : ;;
    flows/faults/*) echo "$G_FAULTS" ;;
    flows/subflows/*) flow_groups "$1" ;;
    flows/*.yaml) flow_groups "$1" ;;
    flows/*) echo ALL ;;
    db/*) echo ALL ;;                 # cenários/seeds entram em todo grupo que os usa
    scripts/*|Makefile) echo ALL ;;   # lib.sh, run-suite, run-flow, db-seed, proxy...
    docs/*|*.md|*.txt|LICENSE|.github/*) : ;;

    # ===== flutter-workshop-front =====
    lib/main.dart|lib/app_route.dart) echo ALL ;;
    lib/core/*) echo ALL ;;
    lib/utils/customer_gender_util.dart) echo "$G_CUSTOMER" ;;
    lib/utils/filter_utils.dart) echo "$G_LIST" ;;
    lib/utils/*) echo ALL ;;
    lib/models/customer/*) echo "$G_CUSTOMER" ;;
    lib/models/customer_device/*) echo "$G_DEVICE" ;;
    lib/models/service_order/*) echo "$G_ORDER_ALL" ;;
    lib/models/whatsapp/*|lib/models/notification_template/*) echo "$G_WHATSAPP" ;;
    lib/models/auth/*) echo ALL ;;
    lib/models/home_table/*|lib/models/device_statistics/*) echo "$G_HOME" ;;
    lib/models/pageable/*) echo "$G_LIST" ;;
    lib/models/colors/*|lib/models/device_brand/*|lib/models/technician/*) echo "$G_CATALOG" ;;
    lib/models/types_brands_models/*|lib/models/device_type.dart) echo "$G_CATALOG" ;;
    lib/models/service_order_photo/*) echo "f2" ;;
    lib/models/*) echo ALL ;;
    lib/repositories/service_order/*) echo "$G_ORDER_ALL" ;;
    lib/repositories/customer/*) echo "$G_CUSTOMER" ;;
    lib/repositories/customer_device/*) echo "$G_DEVICE" ;;
    lib/repositories/whatsapp/*|lib/repositories/notification_template/*) echo "$G_WHATSAPP" ;;
    lib/repositories/catalog/*) echo "$G_CATALOG" ;;
    lib/repositories/service_order_photo/*) echo "f2" ;;
    lib/repositories/*) echo ALL ;;
    lib/services/service_order/*) echo "$G_ORDER_ALL" ;;
    lib/services/customer/*) echo "$G_CUSTOMER" ;;
    lib/services/customer_contact/*) echo "$G_CONTACT" ;;
    lib/services/customer_device/*|lib/services/device_data/*) echo "$G_DEVICE" ;;
    lib/services/payment/*) echo "$G_PAYMENT" ;;
    lib/services/whatsapp/*|lib/services/notification_template/*) echo "$G_WHATSAPP" ;;
    lib/services/auth/*) echo ALL ;;  # login/crachá: todo flow depende
    lib/services/update/*) echo "base" ;;
    lib/services/color/*|lib/services/technician/*|lib/services/types_brands_models/*) echo "$G_CATALOG" ;;
    lib/services/service_order_photo/*) echo "f2" ;;
    lib/services/*) echo ALL ;;
    lib/pages/service_orders/new_order/*) echo "$G_ORDER_NEW" ;;
    lib/pages/service_orders/details/photos/*) echo "f2 $G_ORDER_DETAIL" ;;
    lib/pages/service_orders/details/*) echo "$G_ORDER_DETAIL" ;;
    lib/pages/service_orders/list/*) echo "$G_LIST" ;;
    lib/pages/service_orders/*) echo "$G_ORDER_ALL" ;;
    lib/pages/customers/customer_register/*) echo "base cnpj A1" ;;
    lib/pages/customers/*) echo "base cnpj E F" ;;
    lib/pages/customer_devices/*) echo "$G_DEVICE" ;;
    lib/pages/home/*) echo "$G_HOME" ;;
    lib/pages/settings/messages/*) echo "$G_WHATSAPP" ;;
    lib/pages/settings/*) echo "base" ;;
    lib/pages/setup/*|lib/pages/splash/*|lib/pages/bootstrap_error/*|lib/pages/config_error/*) echo ALL ;;
    lib/pages/*) echo ALL ;;
    lib/widgets/service_order/*) echo "A1 A2 B C D1 D2" ;;
    lib/widgets/design_system/ws_photo_*.dart) echo "f2" ;;
    lib/widgets/customer_device/*|lib/widgets/device_details/*) echo "$G_DEVICE" ;;
    lib/widgets/*) echo ALL ;;        # design_system/core/shared/form_fields: transversal
    lib/*) echo ALL ;;
    test/*) : ;;                      # teste unitário do front: não roda na matriz E2E
    pubspec.yaml|pubspec.lock|analysis_options.yaml|build.yaml) echo ALL ;;
    web/*|assets/*|android/*|ios/*|linux/*|macos/*|windows/*) echo ALL ;;
    installer/*|.env*|.github/*|.agents/*|.claude/*) echo ALL ;;
    *) echo ALL ;;                    # desconhecido: matriz completa (fail-safe)
  esac
}

# --- caminho -> grupos (workshop_rest_api) ----------------------------------------
map_api_path() { # <caminho normalizado, relativo ao repo da API>
  case "$1" in
    # Teste/JUnit da API e docs não entram na matriz E2E.
    */src/test/*|apps/api/src/test/*) : ;;
    *.md|*.txt) : ;;
    */db/migration/*|db/migration/*) echo ALL ;;   # schema novo: matriz inteira
    */db/query/serviceorder/*) echo "$G_ORDER_ALL" ;;
    */db/query/customer/*) echo "$G_CUSTOMER" ;;
    */db/query/customerdevice/*) echo "$G_DEVICE" ;;
    */db/query/*|*/resources/*) echo ALL ;;
    build.gradle*|settings.gradle*|gradle/*|gradlew*|platform/*|infra/*|tools/*|bin/*|scripts/*) echo ALL ;;
    apps/api/build.gradle*|apps/api/Dockerfile*|apps/api/docker/*|apps/api/compose/*) echo ALL ;;
    apps/api/infra/*|apps/api/otel/*|compose/*|*Dockerfile*|*.yml|*.yaml) echo ALL ;;
    # Domínios (ordem importa: transversais/enums/contact/customerdevice/notification antes dos genéricos).
    */workshop/model/ApiKey*|*/workshop/model/RefreshToken*|*/workshop/model/Role*|*/workshop/model/Phone*|*/workshop/model/Platform*) echo ALL ;;
    */enums/*) echo ALL ;;
    *photo*|*Photo*) echo "f2 $G_ORDER_ALL" ;;
    *serviceorder*|*ServiceOrder*) echo "$G_ORDER_ALL" ;;
    *operationalalerts*|*OperationalAlerts*|*alert*|*Alert*) echo "$G_HOME" ;;
    *customercontact*|*CustomerContact*|*/contact/*|*ContactController*) echo "$G_CONTACT" ;;
    *customerdevice*|*CustomerDevice*) echo "$G_DEVICE" ;;
    *customerlookup*|*CustomerLookup*) echo "$G_LIST" ;;
    *whatsapp*|*WhatsApp*|*notification*|*Notification*) echo "$G_WHATSAPP" ;;
    *payment*|*Payment*) echo "$G_PAYMENT" ;;
    *accessory*|*Accessory*) echo "A1 A2 D1" ;;
    *devicestatistics*|*DeviceStatistics*|*deviceStatistics*|*StatisticsCount*) echo "$G_HOME" ;;
    *customer*|*Customer*) echo "$G_CUSTOMER" ;;
    *device*|*Device*) echo "$G_DEVICE" ;;
    *brand*|*Brand*|*/dto/model/*|*/db/query/model/*|*/Model*.java|*/Type*.java|*DeviceType*|*color*|*Color*) echo "$G_CATALOG" ;;
    *technician*|*Technician*) echo "$G_CATALOG" ;;
    *) echo ALL ;;                    # auth/security/config/util/events/model: transversal
  esac
}

# Normaliza o caminho (aceita o prefixo dos 3 repos: útil vindo da raiz do workspace).
normalize_path() {
  local p="$1"
  p="${p#./}"
  case "$p" in
    flutter-workshop-front/*) p="${p#flutter-workshop-front/}" ;;
    workshop_rest_api/*) p="${p#workshop_rest_api/}" ;;
    e2e-maestro/*) p="${p#e2e-maestro/}" ;;
  esac
  printf '%s\n' "$p"
}

# Origem do caminho: front | api | e2e.
classify_path() {
  case "$1" in
    apps/*|build.gradle*|settings.gradle*|gradle/*|gradlew*|platform/*) printf 'api\n' ;;
    lib/*|test/*|pubspec*|analysis_options.yaml|build.yaml|web/*|assets/*) printf 'front\n' ;;
    android/*|ios/*|linux/*|macos/*|windows/*) printf 'front\n' ;;
    *) printf 'e2e\n' ;;
  esac
}

add_path() { # <caminho cru>
  local raw="$1" p origin groups
  [[ -n "$raw" ]] || return 0
  p="$(normalize_path "$raw")"
  [[ -n "$p" ]] || return 0
  [[ -z "${SEEN_PATH[$p]:-}" ]] || return 0
  SEEN_PATH["$p"]=1
  CHANGED_N=$((CHANGED_N + 1))
  origin="$(classify_path "$p")"
  case "$origin" in
    api) groups="$(map_api_path "$p")" ;;
    front) groups="$(map_path "$p")" ;;
    *) groups="$(map_path "$p")" ;;
  esac
  if [[ "$groups" == "ALL" ]]; then
    FULL_FLAG=1
    [[ -n "$FULL_REASON" ]] || FULL_REASON="$p"
    PATHS_LABELED+=("$origin $p -> matriz completa")
  elif [[ -z "$groups" ]]; then
    PATHS_LABELED+=("$origin $p -> (sem impacto)")
  else
    add_groups "$groups"
    PATHS_LABELED+=("$origin $p -> $groups")
  fi
}

# --- argumentos -------------------------------------------------------------------
RANGE=""
FRONT_REPO="$FRONT_DIR"
FRONT_REPO_SET=0
API_REPO=""
API_REPO_SET=0
API_RANGE=""
FILES_MODE=0
FILES_LIST=()
GROUPS_MODE=0        # 0 = legado, 1 = --groups, 2 = --groups-only
POSITIONAL=()
_spec=""

append_paths() { # <lista com vírgulas/espaços>
  local spec="${1//,/ }" p
  for p in $spec; do
    [[ -n "$p" ]] && FILES_LIST+=("$p")
  done
}

while (( $# )); do
  case "$1" in
    --range)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--range exige um valor (ex.: origin/main..HEAD)." >&2; exit 2; }
      RANGE="$2"; shift 2 ;;
    --range=*)
      RANGE="${1#--range=}"; [[ -n "$RANGE" ]] || { echo "--range exige um valor." >&2; exit 2; }; shift ;;
    --front|--front-dir)
      [[ $# -ge 2 ]] || { echo "$1 exige um diretório." >&2; exit 2; }
      FRONT_REPO="$2"; FRONT_REPO_SET=1; shift 2 ;;
    --front=*|--front-dir=*)
      FRONT_REPO="${1#*=}"; FRONT_REPO_SET=1; shift ;;
    --api|--api-dir)
      [[ $# -ge 2 && -n "$2" ]] || { echo "$1 exige um diretório." >&2; exit 2; }
      API_REPO="$2"; API_REPO_SET=1; shift 2 ;;
    --api=*|--api-dir=*)
      API_REPO="${1#*=}"; API_REPO_SET=1; shift ;;
    --api-range)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--api-range exige um valor." >&2; exit 2; }
      API_RANGE="$2"; API_REPO_SET=1; shift 2 ;;
    --api-range=*)
      API_RANGE="${1#--api-range=}"; API_REPO_SET=1
      [[ -n "$API_RANGE" ]] || { echo "--api-range exige um valor." >&2; exit 2; }
      shift ;;
    --files|--files=*)
      FILES_MODE=1
      if [[ "$1" == "--files" ]]; then
        [[ $# -ge 2 ]] || { echo "--files exige uma lista de caminhos (ou '-' para stdin)." >&2; exit 2; }
        _spec="$2"; shift 2
      else
        _spec="${1#--files=}"; shift
      fi
      if [[ "$_spec" == "-" ]]; then
        while IFS= read -r _line; do append_paths "$_line"; done
      else
        append_paths "$_spec"
      fi
      ;;
    --groups) GROUPS_MODE=1; shift ;;
    --groups-only) GROUPS_MODE=2; shift ;;
    -h|--help) usage ;;
    --) shift; POSITIONAL+=("$@"); break ;;
    -*) echo "[e2e-impactado] flag desconhecida: $1" >&2; usage ;;
    *) POSITIONAL+=("$1"); shift ;;
  esac
done

# Posicionais (retrocompatibilidade): <range> [front_dir]
for _p in "${POSITIONAL[@]}"; do
  if [[ -z "$RANGE" && "$_p" == *..* ]]; then
    RANGE="$_p"
  elif (( FRONT_REPO_SET == 0 )) && [[ -d "$_p" ]]; then
    FRONT_REPO="$_p"; FRONT_REPO_SET=1
  elif [[ -z "$RANGE" ]]; then
    RANGE="$_p"
  else
    echo "[e2e-impactado] argumento extra ignorado: $_p" >&2
  fi
done

if (( GROUPS_MODE == 0 && FILES_MODE == 1 )); then
  echo "--files exige --groups ou --groups-only (sem grupos não há o que mapear)." >&2
  exit 2
fi
if (( GROUPS_MODE == 0 && API_REPO_SET == 1 )); then
  echo "--api exige --groups ou --groups-only (sem grupos não há o que mapear)." >&2
  exit 2
fi
# Sem --range e sem --files não há diff para analisar.
if [[ -z "$RANGE" ]] && (( FILES_MODE == 0 )); then usage; fi

LEGACY=0
(( GROUPS_MODE == 0 )) && LEGACY=1

is_git_repo() { git -C "$1" rev-parse --git-dir >/dev/null 2>&1; }
resolve_commit() { git -C "$1" rev-parse --verify --quiet "${2##*..}^{commit}" >/dev/null 2>&1; }

# Front: default FRONT_DIR do .env; '-' desliga.
FRONT_ACTIVE=0
if [[ "$FRONT_REPO" != "-" && -n "$FRONT_REPO" ]]; then
  if is_git_repo "$FRONT_REPO"; then
    FRONT_ACTIVE=1
  elif (( LEGACY == 1 )); then
    echo "[e2e-impactado] não é repo git: $FRONT_REPO" >&2
    exit 2
  else
    echo "[e2e-impactado] AVISO: front não é repo git ($FRONT_REPO): diff do front ignorado." >&2
  fi
fi

# API: só quando pedida (--api/--api-dir/--api-range).
API_ACTIVE=0
if (( API_REPO_SET == 1 )) && [[ "$API_REPO" != "-" && -n "$API_REPO" ]]; then
  if is_git_repo "$API_REPO"; then
    API_ACTIVE=1
  else
    echo "[e2e-impactado] AVISO: API não é repo git ($API_REPO): diff da API ignorado." >&2
  fi
fi
[[ -n "$API_RANGE" ]] || API_RANGE="$RANGE"

# --- diff do front: identifiers (relatório legado) e caminhos ----------------------
DIFF=""
HEAD_REF=""
if (( FRONT_ACTIVE == 1 )) && [[ -n "$RANGE" ]]; then
  HEAD_REF="${RANGE##*..}"
  HEAD_REF="${HEAD_REF:-HEAD}"
  resolve_commit "$FRONT_REPO" "$RANGE" || {
    echo "[e2e-impactado] range inválido para o front ($FRONT_REPO): $RANGE" >&2
    exit 2
  }
  DIFF="$(git -C "$FRONT_REPO" diff --unified=0 "$RANGE" -- 'lib/**.dart' 'lib/*.dart' 2>/dev/null || true)"
fi

# --- coleta de caminhos -----------------------------------------------------------
if (( FILES_MODE == 1 )); then
  for _p in "${FILES_LIST[@]}"; do add_path "$_p"; done
else
  if (( FRONT_ACTIVE == 1 )) && [[ -n "$RANGE" ]]; then
    while IFS= read -r _p; do add_path "$_p"; done < <(git -C "$FRONT_REPO" diff --name-only "$RANGE" 2>/dev/null || true)
  fi
  if (( API_ACTIVE == 1 )) && [[ -n "$API_RANGE" ]]; then
    if resolve_commit "$API_REPO" "$API_RANGE"; then
      while IFS= read -r _p; do add_path "$_p"; done < <(git -C "$API_REPO" diff --name-only "$API_RANGE" 2>/dev/null || true)
    else
      echo "[e2e-impactado] range inválido para a API ($API_REPO): $API_RANGE (diff da API ignorado)." >&2
    fi
  fi
fi

# --- identifiers de Semantics removidos/renomeados --------------------------------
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

# Imprime o relatório legado e marca IDENT_RC=1 quando algum flow é afetado.
# REPORT_QUIET=1 (--groups-only) calcula os mesmos grupos sem escrever no stdout.
IDENT_RC=0
REPORT_QUIET=0
say() { (( REPORT_QUIET == 0 )) && printf '%s\n' "$*"; return 0; }
report_identifiers() {
  local range="$1" removed id files flow g
  removed="$(comm -23 <(extract_ids -) <(extract_ids +))"
  if [[ -z "$removed" ]]; then
    say "E2E impactado: nenhum identifier de Semantics removido/renomeado em $range."
    return 0
  fi
  say "Identifiers removidos/renomeados em $range:"
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    # Ainda citado em lib/ no head (ex.: só mudou de arquivo): não é remoção.
    if git -C "$FRONT_REPO" grep -qF -- "'$id" "$HEAD_REF" -- lib 2>/dev/null; then
      continue
    fi
    files="$(grep -rlF -- "$id" "$E2E_ROOT/flows" 2>/dev/null | sed "s|^$E2E_ROOT/||" | sort || true)"
    if [[ -n "$files" ]]; then
      IDENT_RC=1
      say "  $id"
      (( REPORT_QUIET == 1 )) || sed 's/^/      -> /' <<<"$files"
      # Grupos dos flows que usam o identifier (basename -> grupo, via run-suite.sh).
      if (( GROUPS_MODE != 0 )); then
        while IFS= read -r flow; do
          while IFS= read -r g; do
            [[ -n "$g" ]] && add_groups "$g"
          done < <(flow_groups "$flow")
        done <<<"$files"
      fi
    else
      say "  $id (nenhum flow)"
    fi
  done <<<"$removed"
  return 0
}

if (( GROUPS_MODE == 2 )); then REPORT_QUIET=1; fi
if (( FRONT_ACTIVE == 1 )) && [[ -n "$RANGE" ]]; then
  report_identifiers "$RANGE"
fi

# --- relatório de grupos ----------------------------------------------------------
ordered_groups() {
  if (( FULL_FLAG == 1 )); then
    printf '%s\n' "$FULL_MATRIX"
    return 0
  fi
  local g out=""
  for g in "${CANON_GROUPS[@]}"; do
    [[ -n "${GROUP_SET[$g]:-}" ]] && out+="${out:+ }$g"
  done
  printf '%s\n' "${out:-$NO_IMPACT_GROUPS}"
}

RECO=""
if (( GROUPS_MODE == 0 )); then
  # Modo legado: saída e exit iguais aos de antes (1 = há flows afetados).
  exit "$IDENT_RC"
fi

RECO="$(ordered_groups)"

if (( GROUPS_MODE == 2 )); then
  # Só tokens válidos do run-suite.sh, ordem canônica, nunca vazio.
  printf '%s\n' "$RECO"
  exit 0
fi

# --groups: relatório de caminhos + linha final pronta para o run-suite.sh.
echo "Arquivos alterados analisados: $CHANGED_N"
if (( CHANGED_N == 0 )); then
  echo "  (nenhum caminho no diff ou em --files)"
else
  printf '%s\n' "${PATHS_LABELED[@]}" | sed 's/^/  /'
fi
if (( FULL_FLAG == 1 )); then
  echo "  matriz completa: caminho transversal/desconhecido ($FULL_REASON)"
fi
echo "Grupos recomendados: $RECO"
if [[ "$RECO" == "$NO_IMPACT_GROUPS" ]]; then
  echo "  (sem impacto em código do app: docs/README/teste unitário) — a matriz completa continua obrigatória no fechamento do Module na main."
fi
echo "  bash e2e-maestro/scripts/run-suite.sh $RECO"
exit 0
