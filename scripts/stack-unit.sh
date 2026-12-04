#!/usr/bin/env bash
# Helper da unidade systemd transitória de usuário usada por stack-up.sh.
#
# stack-up.sh relança a si mesmo em `systemd-run --user --remain-after-exit`,
# para que API/proxy/web/Fake WAHA/watchdog fiquem fora do cgroup da sessão do
# agente e sobrevivam quando o chamador termina. Este arquivo concentra o que é
# comum a stack-up.sh, stack-down.sh e stack-procs.sh:
#   - derivação do nome (`stack-<slug>`) a partir das refs de API/front;
#   - detecção de systemd de usuário disponível;
#   - leitura/escrita do marcador `.runs/stack-unit.env`.
#
# Requer lib.sh já carregado (define E2E_ROOT). Não use isolado.
# shellcheck disable=SC2034

# Marcador gravado ANTES de iniciar a unidade: se o stack-up falhar antes de
# escrever .runs/stack.env, stack-down.sh ainda encontra o nome da unidade.
STACK_UNIT_MARKER="${STACK_UNIT_MARKER:-$E2E_ROOT/.runs/stack-unit.env}"

# Variáveis de ambiente do chamador que o script relançado precisa receber.
# As demais vêm do .env, que o próprio script carrega dentro da unidade.
STACK_FORWARD_ENV=(
  API_DIR FRONT_DIR
  E2E_VIEWPORT E2E_RUNS_DIR
  E2E_DB_HOST E2E_DB_PORT E2E_DB_NAME E2E_DB_USER E2E_DB_PASSWORD
  E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT
  E2E_WAHA_HOST E2E_WAHA_PORT E2E_WAHA_SESSION E2E_WAHA_API_KEY
  E2E_WAHA_PHONE E2E_WAHA_PUSH_NAME E2E_WAHA_START_STATUS E2E_WAHA_TIMEOUT_SEC
  E2E_WAHA_MODE E2E_WAHA_CONTAINER E2E_WAHA_IMAGE E2E_WAHA_VOLUME
  E2E_STORAGE_NAMESPACE
  WHATSAPP_NOTIFICATIONS_ENABLED WHATSAPP_PROVIDER
  WAHA_BASE_URL WAHA_SESSION WAHA_API_KEY
  WHATSAPP_DEV_REDIRECT_TO WHATSAPP_DEV_ALLOWLIST
  E2E_CORS_EXTRA_ORIGINS
)

# `true` se `systemd-run` e um gerenciador de usuário estão acessíveis. É o
# mesmo teste que autoriza o relançamento; sem ele, vale o caminho `setsid`.
stack_systemd_available() {
  command -v systemd-run >/dev/null 2>&1 || return 1
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl --user show-environment >/dev/null 2>&1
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

stack_unit_marker_write() {
  local unit="$1" tmp
  mkdir -p "$(dirname "$STACK_UNIT_MARKER")"
  tmp="$STACK_UNIT_MARKER.tmp.$$"
  printf 'STACK_SYSTEMD_UNIT=%s\n' "$unit" >"$tmp"
  mv "$tmp" "$STACK_UNIT_MARKER"
}

stack_unit_marker_read() {
  local value
  [[ -f "$STACK_UNIT_MARKER" ]] || return 1
  value="$(sed -n 's/^STACK_SYSTEMD_UNIT=//p' "$STACK_UNIT_MARKER" | head -n1)"
  [[ -n "$value" ]] || return 1
  printf '%s\n' "$value"
}
