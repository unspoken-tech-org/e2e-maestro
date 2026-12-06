#!/usr/bin/env bash
# Helper da unidade systemd transitória de usuário usada por stack-up.sh.
#
# stack-up.sh relança a si mesmo em `systemd-run --user --remain-after-exit`,
# para que API/proxy/web/Fake WAHA/watchdog fiquem fora do cgroup da sessão do
# agente e sobrevivam quando o chamador termina. Este arquivo concentra o que é
# comum a stack-up.sh, stack-down.sh e stack-procs.sh:
#   - derivação do nome (`stack-<slug>`) a partir das refs de API/front;
#   - detecção de systemd de usuário disponível;
#   - leitura/escrita do marcador `.runs/stack-unit.env`;
#   - geração do EnvironmentFile 0600 com o ambiente repassado à unidade.
#
# Requer lib.sh já carregado (define E2E_ROOT). Não use isolado.
# shellcheck disable=SC2034

# Marcador gravado ANTES de iniciar a unidade: se o stack-up falhar antes de
# escrever .runs/stack.env, stack-down.sh ainda encontra o nome da unidade.
STACK_UNIT_MARKER="${STACK_UNIT_MARKER:-$E2E_ROOT/.runs/stack-unit.env}"

# EnvironmentFile 0600 lido pelo systemd no start da unidade. Fica fora da
# linha de comando para valores sensíveis não aparecerem em `ps`/`systemctl
# show`. Com Type=exec o stack-up apaga o arquivo logo após o systemd-run
# retornar; em versões antigas do systemd (sem Type=exec) ele fica até o
# stack-down.sh.
STACK_UNIT_ENV_FILE="${STACK_UNIT_ENV_FILE:-$E2E_ROOT/.runs/stack-unit.envfile}"

# Variáveis de ambiente do chamador que o script relançado precisa receber.
# Além desta lista explícita, stack_unit_env_file_write() repassa por prefixo
# todo E2E_*, WAHA_*, WHATSAPP_*, FLUTTER_*, DART_* e PUB_*. As demais vêm do
# .env, que o próprio script carrega dentro da unidade.
STACK_FORWARD_ENV=(
  API_DIR FRONT_DIR
  MAESTRO_HOME MAESTRO_BIN
  PATH HOME USER LOGNAME SHELL LANG LANGUAGE LC_ALL LC_MESSAGES TZ TERM
  XDG_RUNTIME_DIR XDG_CONFIG_HOME XDG_CACHE_HOME XDG_DATA_HOME TMPDIR
  SSH_AUTH_SOCK SSH_AGENT_PID
  GIT_SSH GIT_SSH_COMMAND GIT_ASKPASS
  DOCKER_HOST DOCKER_CONTEXT DOCKER_CONFIG
  MAVEN_OPTS GRADLE_OPTS GRADLE_USER_HOME
  JAVA_HOME JAVA_TOOL_OPTIONS _JAVA_OPTIONS
  PUB_CACHE FLUTTER_ROOT
  http_proxy https_proxy no_proxy HTTP_PROXY HTTPS_PROXY NO_PROXY
)
STACK_FORWARD_ENV_PREFIXES=(E2E_ WAHA_ WHATSAPP_ FLUTTER_ DART_ PUB_)

# `true` se `systemd-run` e um gerenciador de usuário estão acessíveis. É o
# mesmo teste que autoriza o relançamento; sem ele, vale o caminho `setsid`.
stack_systemd_available() {
  command -v systemd-run >/dev/null 2>&1 || return 1
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl --user show-environment >/dev/null 2>&1
}

# `--expand-environment=no` existe desde o systemd 254. Em versões antigas,
# stack-up.sh escapa `$` nos argumentos antes de chamar o systemd-run.
stack_systemd_expand_environment_supported() {
  command -v systemd-run >/dev/null 2>&1 || return 1
  systemd-run --help 2>&1 | grep -q -- '--expand-environment'
}

# `Type=exec` existe desde o systemd 240. É o que garante que o systemd-run só
# retorna depois que o systemd leu o EnvironmentFile e deu exec no script
# relançado — e portanto que o envfile com segredos pode sair do disco na hora.
stack_systemd_type_exec_supported() {
  local version
  version="$(systemctl --version 2>/dev/null | awk 'NR == 1 { print $2 }')"
  [[ "$version" =~ ^[0-9]+$ ]] || return 1
  (( version >= 240 ))
}

# Estado do linger do usuário (yes/no) quando loginctl está disponível.
stack_linger_state() {
  command -v loginctl >/dev/null 2>&1 || return 1
  local user="${USER:-}"
  [[ -n "$user" ]] || user="$(id -un)"
  loginctl show-user "$user" -p Linger --value 2>/dev/null
}

# Normaliza uma ref para [a-z0-9-], sem `--` repetidos nem `-` nas pontas.
stack_slugify() {
  local slug="${1,,}"
  slug="${slug//[^a-z0-9]/-}"
  while [[ "$slug" == *--* ]]; do
    slug="${slug//--/-}"
  done
  slug="${slug#-}"
  slug="${slug%-}"
  slug="${slug:0:40}"
  slug="${slug%-}"
  if [[ -z "$slug" ]]; then
    slug="default"
  fi
  printf '%s\n' "$slug"
}

# Nome da unidade a partir das refs. Refs iguais (caso comum de --branch)
# geram um único slug; refs diferentes são combinadas para não colidir.
stack_unit_name() {
  local api_ref="$1" front_ref="$2" api_slug front_slug
  api_slug="$(stack_slugify "$api_ref")"
  front_slug="$(stack_slugify "$front_ref")"
  if [[ "$api_slug" != "$front_slug" ]]; then
    api_slug="${api_slug:0:24}"
    api_slug="${api_slug%-}"
    front_slug="${front_slug:0:24}"
    front_slug="${front_slug%-}"
    api_slug+="-$front_slug"
  fi
  printf 'stack-%s\n' "$api_slug"
}

# Unidade existe no gerenciador? (carregada, inclusive failed/inactive)
stack_unit_known() {
  local unit="$1" load_state
  [[ -n "$unit" ]] || return 1
  load_state="$(systemctl --user show -p LoadState --value "$unit" 2>/dev/null || true)"
  [[ "$load_state" == "loaded" ]]
}

# active | activating | inactive | failed | ausente | sem-systemd
stack_unit_state() {
  local unit="$1" state
  if ! stack_systemd_available; then
    printf 'sem-systemd\n'
    return 0
  fi
  if ! stack_unit_known "$unit"; then
    printf 'ausente\n'
    return 0
  fi
  state="$(systemctl --user is-active "$unit" 2>/dev/null || true)"
  printf '%s\n' "${state:-desconhecido}"
}

# Escapa um valor para o parser de EnvironmentFile do systemd: dentro de aspas
# duplas valem \" e \\; `$` e `%` são literais (não há expansão no arquivo).
stack_env_file_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '%s' "$value"
}

# Grava em $1 um EnvironmentFile 0600 com o ambiente do chamador. Usa lista
# explícita + prefixos conhecidos, deduplicando nomes. Variáveis com newline
# não são representáveis no formato e são ignoradas com aviso.
stack_unit_env_file_write() {
  local out="$1" tmp var value prefix
  local -a names=()
  local -A seen=()

  for var in "${STACK_FORWARD_ENV[@]}"; do
    if [[ -v "$var" ]]; then
      seen["$var"]=1
    fi
  done
  while IFS= read -r var; do
    [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    for prefix in "${STACK_FORWARD_ENV_PREFIXES[@]}"; do
      if [[ "$var" == "$prefix"* ]]; then
        seen["$var"]=1
        break
      fi
    done
  done < <(compgen -e)
  if (( ${#seen[@]} > 0 )); then
    mapfile -t names < <(printf '%s\n' "${!seen[@]}" | LC_ALL=C sort)
  else
    names=()
  fi

  mkdir -p "$(dirname "$out")"
  tmp="$( (umask 077; mktemp "$out.tmp.XXXXXX") )" || return 1
  chmod 600 "$tmp"
  if ! {
    printf '# Ambiente repassado por stack-up.sh à unidade systemd transitória.\n'
    for var in "${names[@]}"; do
      value="${!var}"
      if [[ "$value" == *$'\n'* ]]; then
        printf '[stack] AVISO: %s contém newline; não será repassada à unidade.\n' "$var" >&2
        continue
      fi
      printf '%s="%s"\n' "$var" "$(stack_env_file_escape "$value")"
    done
  } >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  chmod 600 "$tmp"
  mv -f "$tmp" "$out"
}

# Cria um EnvironmentFile 0600 vazio com nome único por execução. O nome único
# impede que uma segunda execução concorrente do mesmo slug apague (ou
# sobrescreva) o envfile da primeira ao falhar no systemd-run.
stack_unit_env_file_new() {
  local dir
  dir="$(dirname "$STACK_UNIT_ENV_FILE")"
  mkdir -p "$dir"
  (umask 077; mktemp "$dir/stack-unit.envfile.XXXXXX")
}

stack_unit_env_file_remove() {
  local file="${1:-$STACK_UNIT_ENV_FILE}"
  [[ -f "$file" ]] || return 0
  rm -f "$file"
}

stack_unit_marker_write() {
  local unit="$1" tmp
  mkdir -p "$(dirname "$STACK_UNIT_MARKER")"
  tmp="$STACK_UNIT_MARKER.tmp.$$"
  printf 'STACK_SYSTEMD_UNIT=%s\n' "$unit" >"$tmp"
  mv "$tmp" "$STACK_UNIT_MARKER"
}

# Cria o marcador apenas se ele ainda não existir, de forma atômica (link). Se
# outra execução concorrente venceu a corrida, retorna 1 sem tocar no arquivo
# dela — quem chama decide se ainda pode seguir.
stack_unit_marker_create() {
  local unit="$1" tmp
  mkdir -p "$(dirname "$STACK_UNIT_MARKER")"
  tmp="$(mktemp "$STACK_UNIT_MARKER.tmp.XXXXXX")" || return 1
  printf 'STACK_SYSTEMD_UNIT=%s\n' "$unit" >"$tmp"
  if ln "$tmp" "$STACK_UNIT_MARKER" 2>/dev/null; then
    rm -f "$tmp"
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Desfaz a escrita do marcador sem apagar o de outra execução: restaura o
# conteúdo anterior quando ele já existia, ou remove só o que esta criou.
stack_unit_marker_rollback() {
  local changed="$1" before_exists="$2" before_content="$3"
  (( changed )) || return 0
  if (( before_exists )); then
    printf '%s' "$before_content" >"$STACK_UNIT_MARKER"
  else
    rm -f "$STACK_UNIT_MARKER"
  fi
}

stack_unit_marker_read() {
  local value
  [[ -f "$STACK_UNIT_MARKER" ]] || return 1
  value="$(sed -n 's/^STACK_SYSTEMD_UNIT=//p' "$STACK_UNIT_MARKER" | head -n1)"
  [[ -n "$value" ]] || return 1
  printf '%s\n' "$value"
}
