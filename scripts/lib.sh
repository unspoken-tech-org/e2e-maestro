#!/usr/bin/env bash
set -euo pipefail

E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Variáveis de configuração *por execução*: o valor vindo do ambiente do chamador
# vence o `.env`. O `.env` é carregado com `set -a`, então sem isso ele sobrescreveria
# tudo e uma stack isolada (worker) não conseguiria trocar banco/portas/estado:
#   E2E_RUNS_DIR=.runs/w2 E2E_DB_NAME=workshop_db_w2 E2E_S3_BUCKET=e2e-photos-w2 \
#   E2E_API_PORT=8095 E2E_PROXY_PORT=8096 E2E_WEB_PORT=3002 \
#     bash e2e-maestro/scripts/api-start.sh
# API_DIR/FRONT_DIR também são overrides: stack-up.sh aponta ambos para as
# worktrees em .runs/worktrees (inclusive nos workers 2..N via workers-up.sh).
_E2E_OVERRIDE_VARS=(
  API_DIR FRONT_DIR
  E2E_VIEWPORT
  E2E_RUNS_DIR
  E2E_DB_HOST E2E_DB_PORT E2E_DB_NAME E2E_DB_USER E2E_DB_PASSWORD
  E2E_DB_ADMIN_NAME
  # Gateway S3 das fotos da OS (F2/WORKS-118): worker isola por bucket.
  E2E_S3_HOST E2E_S3_PORT E2E_S3_REGION E2E_S3_ACCESS_KEY E2E_S3_SECRET_KEY
  E2E_S3_BUCKET E2E_PHOTOS_STORAGE
  E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT
  E2E_API_TIMEOUT_SEC E2E_WEB_TIMEOUT_SEC E2E_WATCH_INTERVAL_SEC
  E2E_API_LOG_FILE E2E_ADMIN_API_KEY
  E2E_WAHA_HOST E2E_WAHA_PORT E2E_WAHA_SESSION E2E_WAHA_API_KEY
  E2E_WAHA_MODE E2E_WAHA_CONTAINER E2E_WAHA_IMAGE E2E_WAHA_VOLUME
  E2E_WAHA_TIMEOUT_SEC E2E_WAHA_PHONE E2E_WAHA_PUSH_NAME E2E_WAHA_START_STATUS
  E2E_STORAGE_NAMESPACE
  # Flutter Web (WORKS-68): modo (profile|dev) e diretório do cache de builds.
  E2E_WEB_MODE E2E_WEB_CACHE_DIR
  # Isolamento de workers por sessão (WORKS-60): o chamador decide a sessão/modo.
  E2E_USE_PORTLESS E2E_SESSION_ID E2E_WORKER
  # WhatsApp da API: stack-up.sh exporta estes valores para a API e eles não
  # podem ser sobrescritos por um .env local ao sourcing deste arquivo.
  WHATSAPP_NOTIFICATIONS_ENABLED WHATSAPP_PROVIDER
  WAHA_BASE_URL WAHA_SESSION WAHA_API_KEY
  WHATSAPP_DEV_REDIRECT_TO WHATSAPP_DEV_ALLOWLIST
  E2E_CORS_EXTRA_ORIGINS
)
declare -A _CALLER_ENV=()
for _var in "${_E2E_OVERRIDE_VARS[@]}"; do
  if [[ -n "${!_var-}" ]]; then
    _CALLER_ENV["$_var"]="${!_var}"
  fi
done

if [[ -f "$E2E_ROOT/.env" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$E2E_ROOT/.env"
  set +a
elif [[ -f "$E2E_ROOT/.env.example" ]]; then
  set -a
  # shellcheck disable=SC1091
  source "$E2E_ROOT/.env.example"
  set +a
fi

# Nomes (não valores) que vieram do ambiente do chamador: as portas da stack só são
# "pinadas" quando exportadas de fato — `.env`/`.env.example` são default, não pin.
# Consumido por e2e_caller_set() no bloco portless abaixo.
_E2E_CALLER_SET=("${!_CALLER_ENV[@]}")
for _var in "${!_CALLER_ENV[@]}"; do
  # printf -v preserva o atributo de export (herdado do ambiente do chamador).
  printf -v "$_var" '%s' "${_CALLER_ENV[$_var]}"
done
unset _var _CALLER_ENV _E2E_OVERRIDE_VARS

# Diretório de estado por execução (pids, logs, trace do proxy, saída do Maestro).
# `E2E_RUNS_DIR` permite isolar workers (ex.: E2E_RUNS_DIR=.runs/w2); caminhos
# relativos são resolvidos a partir de $E2E_ROOT para não depender do CWD.
E2E_RUNS_DIR="${E2E_RUNS_DIR:-$E2E_ROOT/.runs}"
if [[ "$E2E_RUNS_DIR" != /* ]]; then
  E2E_RUNS_DIR="$E2E_ROOT/${E2E_RUNS_DIR#./}"
fi
RUNS_DIR="$E2E_RUNS_DIR"
[[ "${E2E_LIB_READONLY:-0}" == "1" ]] || mkdir -p "$RUNS_DIR"

E2E_DB_HOST="${E2E_DB_HOST:-127.0.0.1}"
E2E_DB_PORT="${E2E_DB_PORT:-5545}"
E2E_DB_NAME="${E2E_DB_NAME:-workshop_db}"
E2E_DB_USER="${E2E_DB_USER:-workshop_admin}"
E2E_DB_PASSWORD="${E2E_DB_PASSWORD:-pass}"
E2E_API_PORT="${E2E_API_PORT:-8085}"
E2E_PROXY_PORT="${E2E_PROXY_PORT:-8086}"
E2E_WEB_PORT="${E2E_WEB_PORT:-3000}"
# Fake WAHA (scripts/waha-mock.py): porta isolada das demais e chave sintética
# local. `E2E_WAHA_API_KEY=""` desliga a validação de X-Api-Key no mock.
E2E_WAHA_HOST="${E2E_WAHA_HOST:-127.0.0.1}"
E2E_WAHA_PORT="${E2E_WAHA_PORT:-3010}"
E2E_WAHA_SESSION="${E2E_WAHA_SESSION:-default}"
E2E_WAHA_API_KEY="${E2E_WAHA_API_KEY:-e2e-maestro-waha-key-synthetic}"
E2E_WAHA_PHONE="${E2E_WAHA_PHONE:-5511987654321}"
E2E_WAHA_PUSH_NAME="${E2E_WAHA_PUSH_NAME:-Oficina E2E}"
E2E_WAHA_START_STATUS="${E2E_WAHA_START_STATUS:-SCAN_QR_CODE}"
# WAHA real em Docker (scripts/waha-real-start.sh): mesma imagem + digest do
# apps/api/compose/{local,production}.yml do workshop_rest_api (engine NOWEB).
# O container fica restrito a 127.0.0.1 e usa uma chave sintética, nunca real.
E2E_WAHA_CONTAINER="${E2E_WAHA_CONTAINER:-e2e-maestro-waha}"
E2E_WAHA_IMAGE="${E2E_WAHA_IMAGE:-devlikeapro/waha:noweb-2026.11.1@sha256:64aa714ae0c25441e2e94f2bcc91ad2174656c5598d7861be4052c9fe5b53022}"
E2E_WAHA_VOLUME="${E2E_WAHA_VOLUME:-${E2E_WAHA_CONTAINER}-sessions}"
E2E_WAHA_TIMEOUT_SEC="${E2E_WAHA_TIMEOUT_SEC:-120}"
# Namespace do storage local do Flutter Web (por worker: e2e_maestro_w2, ...).
E2E_STORAGE_NAMESPACE="${E2E_STORAGE_NAMESPACE:-e2e_maestro}"
E2E_VIEWPORT="${E2E_VIEWPORT:-1920x1400}"
# Modo do Flutter Web (WORKS-68): `profile` (default) builda uma vez por SHA e serve
# o bundle estático por worker; `dev` mantém o caminho legado (`flutter run -d
# web-server`, um build por worker). A validação do valor fica no web-start.sh.
E2E_WEB_MODE="${E2E_WEB_MODE:-profile}"

e2e_psql() {
  PGPASSWORD="$E2E_DB_PASSWORD" psql \
    -h "$E2E_DB_HOST" \
    -p "$E2E_DB_PORT" \
    -U "$E2E_DB_USER" \
    -d "$E2E_DB_NAME" \
    -v ON_ERROR_STOP=1 \
    "$@"
}

port_in_use() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -tln "sport = :$port" | tail -n +2 | grep -q .
  else
    python3 -c "import socket, sys; s=socket.socket(); sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1])))==0 else 1)" "$port"
  fi
}

stop_process_group() {
  local pid_file="$1"
  local label="$2"
  if [[ ! -f "$pid_file" ]]; then
    echo "[$label] nenhum PID encontrado ($pid_file)."
    return 0
  fi
  local pid
  pid="$(cat "$pid_file")"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      if ! kill -0 "$pid" 2>/dev/null; then
        break
      fi
      sleep 0.25
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    echo "[$label] encerrado (pgid/pid=$pid)."
  else
    echo "[$label] processo já não estava rodando (pid=$pid)."
  fi
  rm -f "$pid_file"
}

wait_port_free() {
  local port="$1"
  local label="$2"
  for _ in $(seq 1 20); do
    if ! port_in_use "$port"; then
      return 0
    fi
    sleep 0.25
  done
  if port_in_use "$port"; then
    echo "[$label] AVISO: porta $port ainda está ocupada." >&2
  fi
}

# --- Sessão portless (WORKS-60) ---------------------------------------------------
# Cada stack (API, proxy de falhas, Flutter Web e Fake WAHA) sobe em porta efêmera
# livre e é publicada numa rota HTTPS própria da sessão:
#
#     https://w<k>-<serviço>.<sessão>.localhost   (api|proxy|web|waha)
#
# Duas sessões simultâneas (checkouts/worktrees diferentes, ou E2E_SESSION_ID
# explícito) nunca colidem em porta nem em rota — é isso que libera `--jobs 4..6`.
# O proxy do portless (:443, HTTPS, CA local) é compartilhado e NUNCA é derrubado
# por estes scripts; o teardown remove apenas as rotas da sessão atual.
#
#   E2E_USE_PORTLESS=0   opt-out: volta às portas fixas (8085/8086/3000/3010 + k)
#   E2E_USE_PORTLESS=1   força ligado (falha se `portless` não estiver no PATH)
#   (default: ligado quando `portless` está no PATH)
#   E2E_SESSION_ID=<id>  default: <basename do checkout>-<hash6 do caminho>
#   E2E_WORKER=<k>       worker dono das rotas (default 1; workers-up.sh exporta)
#
# Pré-requisito de host (uma vez por máquina): `portless trust` (CA local no SO e
# no NSSDB do Chrome). Sem isso o Chrome headless recusa o HTTPS .localhost.
E2E_WORKER="${E2E_WORKER:-1}"
E2E_PORTS_FILE="$RUNS_DIR/ports.env"
E2E_ROUTES_FILE="$RUNS_DIR/portless.routes"

# --- Fotos da OS: gateway S3-compatível (F2/WORKS-118) -------------------------------
# Um container (db/compose.e2e.yml) atende todos os workers; o isolamento é por
# BUCKET, como o Postgres isola por database: e2e-photos-w<k>. O endpoint é loopback
# em HTTP: o Chrome trata http://127.0.0.1 como origem confiável (não é mixed content
# na página HTTPS do portless) e o Java assina a URL pelo mesmo host.
# Credenciais sintéticas de teste do harness (as do S3TestServer dos ITs da API são
# outras: `photos-test-access`/`photos-test-secret`). Nunca use credencial real aqui.
E2E_S3_HOST="${E2E_S3_HOST:-127.0.0.1}"
E2E_S3_PORT="${E2E_S3_PORT:-7070}"
E2E_S3_REGION="${E2E_S3_REGION:-us-east-1}"
E2E_S3_ACCESS_KEY="${E2E_S3_ACCESS_KEY:-e2e-photos-test-access}"
E2E_S3_SECRET_KEY="${E2E_S3_SECRET_KEY:-e2e-photos-test-secret-0123456789}"
E2E_S3_BUCKET="${E2E_S3_BUCKET:-e2e-photos-w${E2E_WORKER}}"
# E2E_PHOTOS_STORAGE=0 sobe a API com app.photos.storage.enabled=false (sem gateway).
E2E_PHOTOS_STORAGE="${E2E_PHOTOS_STORAGE:-1}"

e2e_s3_endpoint() { printf 'http://%s:%s\n' "$E2E_S3_HOST" "$E2E_S3_PORT"; }

# Requisição SigV4 mínima ao gateway (curl --aws-sigv4): imprime o status HTTP.
e2e_s3_curl() { # <método> <caminho> [arquivo de saída]
  local method="$1" path="$2" out="${3:-/dev/null}"
  curl -sS -o "$out" -w '%{http_code}' --max-time 10 \
    --aws-sigv4 "aws:amz:${E2E_S3_REGION}:s3" \
    --user "${E2E_S3_ACCESS_KEY}:${E2E_S3_SECRET_KEY}" \
    -X "$method" "$(e2e_s3_endpoint)${path}" 2>/dev/null || true
}

# Gateway respondendo (qualquer status HTTP serve: sem assinatura ele responde 403).
e2e_s3_healthy() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$(e2e_s3_endpoint)/" 2>/dev/null || true)"
  [[ -n "$code" && "$code" != "000" ]]
}

# 200 = bucket existe e é deste gateway; 404 = ausente.
e2e_s3_bucket_exists() { # [bucket]
  local code
  code="$(e2e_s3_curl HEAD "/${1:-$E2E_S3_BUCKET}")"
  [[ "$code" == "200" ]]
}

# Var exportada pelo chamador (não vinda de .env/.env.example).
e2e_caller_set() {
  [[ ${#_E2E_CALLER_SET[@]} -gt 0 ]] || return 1
  [[ " ${_E2E_CALLER_SET[*]} " == *" $1 "* ]]
}

e2e_sanitize_dns() {
  local s
  # LC_ALL=C: sem isso, em locales UTF-8 o intervalo [a-z] do sed inclui letras
  # acentuadas (collation) e "Sessão" passaria com "ã" no hostname. Byte a byte,
  # qualquer coisa fora de [a-z0-9-] vira '-' (e os separadores colapsam).
  s="$(printf '%s' "${1:-}" | LC_ALL=C tr '[:upper:]' '[:lower:]' \
    | LC_ALL=C sed -E 's/[^a-z0-9-]+/-/g; s/-+/-/g; s/^-+//; s/-+$//')"
  s="${s:0:40}"
  printf '%s' "${s%-}"
}

e2e_portless_bin() { command -v portless 2>/dev/null || true; }

# Modo portless: default ligado quando `portless` está no PATH; E2E_USE_PORTLESS=0
# desliga (fallback de portas fixas). E2E_USE_PORTLESS=1 explícito sem o binário é erro.
e2e_portless_enabled() {
  case "${E2E_USE_PORTLESS:-auto}" in
    0|false|no|off) return 1 ;;
  esac
  if [[ -n "$(e2e_portless_bin)" ]]; then
    return 0
  fi
  case "${E2E_USE_PORTLESS:-auto}" in
    1|true|yes|on)
      echo "[portless] ERRO: E2E_USE_PORTLESS=1, mas 'portless' não está no PATH." >&2
      return 2
      ;;
  esac
  return 1
}

# Identificador da sessão, sanitizado para label DNS ([a-z0-9-], máx. 40).
# Determinístico a partir do caminho do checkout: comandos avulsos (workers-up.sh,
# run-flow.sh, ...) resolvem as MESMAS rotas sem precisar repassar a sessão.
e2e_session_id() {
  local base hash
  if [[ -n "${E2E_SESSION_ID:-}" ]]; then
    e2e_sanitize_dns "$E2E_SESSION_ID"
    return 0
  fi
  base="$(e2e_sanitize_dns "$(basename "$E2E_ROOT")")"
  [[ -n "$base" ]] || base="e2e"
  hash="$(printf '%s' "$E2E_ROOT" | sha256sum | cut -c1-6)"
  printf '%s-%s' "$base" "$hash"
}

# Nome da rota portless do componente (api|proxy|web|waha) do worker <k>.
e2e_route_name() {
  printf 'w%s-%s.%s\n' "$1" "$2" "$E2E_SESSION"
}

# Diretório de estado do portless (o mesmo que o binário usa).
e2e_portless_state_dir() { printf '%s\n' "${PORTLESS_STATE_DIR:-$HOME/.portless}"; }

# Porta em que o proxy do portless está (padrão da versão: 443, HTTPS).
e2e_portless_proxy_port() {
  local port=""
  if [[ -f "$(e2e_portless_state_dir)/proxy.port" ]]; then
    port="$(tr -dc '0-9' <"$(e2e_portless_state_dir)/proxy.port" 2>/dev/null || true)"
  fi
  printf '%s\n' "${port:-443}"
}

# Garante o daemon do proxy no ar: sem ele `portless alias` registra a rota, mas as
# URLs saem como http://host:1355 (fallback local) em vez do HTTPS .localhost.
# `portless proxy start` é idempotente e NÃO precisa de root no Linux (o host tem
# net.ipv4.ip_unprivileged_port_start<=443). Nunca derruba um proxy já em uso.
e2e_portless_ensure_proxy() {
  local bin port
  bin="$(e2e_portless_bin)"
  [[ -n "$bin" ]] || return 1
  port="$(e2e_portless_proxy_port)"
  port_in_use "$port" && return 0
  "$bin" proxy start >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do
    port_in_use "$port" && return 0
    sleep 0.1
  done
  echo "[portless] ERRO: proxy não subiu em :$port (rode 'portless proxy start')." >&2
  return 1
}

# URL pública da rota <worker> <serviço>. `portless get` é a fonte da verdade
# (mesmo hostname que o alias registra); fallback: construção direta do hostname.
e2e_route_url() {
  local bin name url proxy_port
  bin="$(e2e_portless_bin)"
  name="$(e2e_route_name "$1" "$2")"
  url=""
  if [[ -n "$bin" ]]; then
    url="$("$bin" get "$name" --json --no-worktree 2>/dev/null \
      | python3 -c 'import json,sys;print(json.load(sys.stdin).get("url",""))' 2>/dev/null || true)"
  fi
  if [[ -z "$url" ]]; then
    # Fallback só para quando o binário não responde: mesmo hostname que o alias
    # registra e a porta do proxy (vazia no padrão 443).
    proxy_port="$(e2e_portless_proxy_port)"
    url="https://$name.localhost"
    [[ "$proxy_port" != 443 ]] && url+=":$proxy_port"
  fi
  printf '%s\n' "$url"
}

# URL interna (loopback) da API: cenários e scripts batem direto nela.
e2e_api_url() { printf 'http://127.0.0.1:%s\n' "$E2E_API_PORT"; }

# URL que o Flutter Web deve usar como BASE_URL e que o Maestro abre: a rota do
# PROXY do worker (AppConfig aceita https://), ou o loopback no modo legado.
e2e_proxy_url() {
  if [[ "$E2E_PORTLESS" == 1 ]]; then
    e2e_route_url "$E2E_WORKER" proxy
  else
    printf 'http://127.0.0.1:%s\n' "$E2E_PROXY_PORT"
  fi
}

# URL do Flutter Web (what Maestro/flow usa como `url:`).
e2e_web_url() {
  if [[ "$E2E_PORTLESS" == 1 ]]; then
    e2e_route_url "$E2E_WORKER" web
  else
    printf 'http://localhost:%s\n' "$E2E_WEB_PORT"
  fi
}

# URL pública do Fake WAHA (a API fala com ele por loopback; a rota é para inspeção).
e2e_waha_url() {
  if [[ "$E2E_PORTLESS" == 1 ]]; then
    e2e_route_url "$E2E_WORKER" waha
  else
    printf 'http://127.0.0.1:%s\n' "$E2E_WAHA_PORT"
  fi
}

# Porta livre efêmera (0 no bind = o kernel escolhe), fora das <já escolhidas>.
e2e_free_port() {
  python3 - "$@" <<'PY'
import socket
import sys

used = {int(a) for a in sys.argv[1:] if a.isdigit()}
for _ in range(50):
    sock = socket.socket()
    try:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    finally:
        sock.close()
    if port not in used:
        print(port)
        sys.exit(0)
print("sem porta livre", file=sys.stderr)
sys.exit(1)
PY
}

e2e_port_stored() {
  [[ -f "$E2E_PORTS_FILE" ]] || return 0
  sed -n "s/^$1=//p" "$E2E_PORTS_FILE" | head -n1
}

e2e_ports_write() {
  local new
  new="$(printf 'E2E_API_PORT=%s\nE2E_PROXY_PORT=%s\nE2E_WEB_PORT=%s\nE2E_WAHA_PORT=%s\n' \
    "$E2E_API_PORT" "$E2E_PROXY_PORT" "$E2E_WEB_PORT" "$E2E_WAHA_PORT")"
  # Reescrever a cada source (lib.sh é carregado por ~80 execuções de flow) só
  # mudaria o mtime; grava apenas quando a tabela muda.
  [[ -f "$E2E_PORTS_FILE" && "$(cat "$E2E_PORTS_FILE")" == "$new" ]] && return 0
  printf '%s\n' "$new" >"$E2E_PORTS_FILE"
}

# Porta pinada pelo chamador: exportada no ambiente e diferente do que está em
# ports.env. Decidido uma vez por processo (e2e_ports_ensure) e nunca realocado; quem
# só repassa a porta do worker (`workers-up.sh --env` -> lib.sh do filho) tem o mesmo
# valor do ports.env e, por isso, não pina.
declare -A _E2E_PINNED_PORT=()

e2e_port_pinned() { [[ -n "${_E2E_PINNED_PORT[${1:-}]:-}" ]]; }

# Portas efetivas desta stack. Modo portless: porta livre efêmera por componente,
# persistida em $RUNS_DIR/ports.env (é para ela que a rota da sessão aponta) e
# reutilizada pelos comandos seguintes; porta pinada pelo chamador vence.
# Modo legado: no-op (a tabela fixa do .env/workers-up.sh continua valendo).
e2e_ports_ensure() {
  [[ "$E2E_PORTLESS" == 1 ]] || return 0
  local var val used=()
  if [[ "${E2E_LIB_READONLY:-0}" == "1" ]]; then
    for var in E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT; do
      val="$(e2e_port_stored "$var")"
      if [[ "$val" =~ ^[0-9]+$ ]] && ! e2e_caller_set "$var"; then
        printf -v "$var" '%s' "$val"
      fi
    done
    return 0
  fi
  for var in E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT E2E_WAHA_PORT; do
    val="$(e2e_port_stored "$var")"
    [[ "$val" =~ ^[0-9]+$ ]] || val=""
    # Pinagem detectada aqui, antes de ports.env ser reescrito com o valor pinado.
    if e2e_caller_set "$var" && [[ -n "${!var}" && "${!var}" != "$val" ]]; then
      _E2E_PINNED_PORT[$var]=1
    fi
    if [[ -n "${_E2E_PINNED_PORT[$var]:-}" ]]; then
      val="${!var}"
    elif [[ -z "$val" ]]; then
      val="$(e2e_free_port "${used[@]}")"
    fi
    printf -v "$var" '%s' "$val"
    used+=("$val")
  done
  e2e_ports_write
}

# Garante a porta do componente livre para esta stack. Em modo portless a porta
# efêmera registrada pode ter sido tomada por outra sessão enquanto esta estava
# parada: realoca e regrava ports.env (a rota é re-registrada no start). Porta
# pinada ou modo legado = erro, como sempre foi. Retorna 1 se seguir ocupada.
e2e_port_reserve() {
  local var="$1" label="$2"
  port_in_use "${!var}" || return 0
  if [[ "$E2E_PORTLESS" == 1 ]] && ! e2e_port_pinned "$var"; then
    printf -v "$var" '%s' "$(e2e_free_port)"
    e2e_ports_write
    echo "[$label] porta efêmera registrada estava ocupada; usando ${!var} (portless)." >&2
    ! port_in_use "${!var}"
    return
  fi
  return 1
}

# Registra (ou atualiza) a rota da sessão para o componente e anota o nome em
# $RUNS_DIR/portless.routes — o teardown remove SÓ o que está anotado aqui.
e2e_route_register() { # <worker> <api|proxy|web|waha> <porta> [flags do alias]
  local k="$1" svc="$2" port="$3" bin name
  shift 3
  [[ "$E2E_PORTLESS" == 1 ]] || return 0
  bin="$(e2e_portless_bin)"
  if [[ -z "$bin" ]]; then
    echo "[portless] ERRO: binário ausente; rode com E2E_USE_PORTLESS=0 ou instale o portless." >&2
    return 1
  fi
  e2e_portless_ensure_proxy || return 1
  name="$(e2e_route_name "$k" "$svc")"
  if ! "$bin" alias "$name" "$port" "$@" >/dev/null 2>&1; then
    echo "[portless] ERRO: falha ao registrar $name -> 127.0.0.1:$port." >&2
    return 1
  fi
  grep -qxF "$name" "$E2E_ROUTES_FILE" 2>/dev/null || printf '%s\n' "$name" >>"$E2E_ROUTES_FILE"
  echo "[portless] $svc: $(e2e_route_url "$k" "$svc") -> 127.0.0.1:$port (sessão $E2E_SESSION)"
}

e2e_route_remove_name() { # <nome> -> remove a rota e o registro local (idempotente)
  local bin="$1" name="$2"
  [[ -n "$name" ]] || return 0
  "$bin" alias --remove "$name" >/dev/null 2>&1 && echo "[portless] rota removida: $name"
  if [[ -f "$E2E_ROUTES_FILE" ]]; then
    grep -vxF "$name" "$E2E_ROUTES_FILE" >"$E2E_ROUTES_FILE.tmp" || true
    mv "$E2E_ROUTES_FILE.tmp" "$E2E_ROUTES_FILE"
  fi
  return 0
}

# Remove SÓ a rota de um componente desta stack (api|proxy|web|waha). Usado pelos
# *-stop.sh: o api-stop.sh do waha-group.sh derruba/religa a API com web e proxy no ar,
# então as rotas dos outros componentes não podem cair junto.
e2e_route_unregister() { # <worker> <serviço>
  local bin
  [[ "$E2E_PORTLESS" == 1 ]] || return 0
  bin="$(e2e_portless_bin)"
  [[ -n "$bin" ]] || return 0
  e2e_route_remove_name "$bin" "$(e2e_route_name "$1" "$2")"
}

# Teardown seletivo: remove as rotas desta stack (worker). Nunca `proxy stop`, nunca
# `clean`, nunca rota de outra sessão/worker.
e2e_routes_teardown_stack() {
  [[ "$E2E_PORTLESS" == 1 && -f "$E2E_ROUTES_FILE" ]] || return 0
  local bin name
  bin="$(e2e_portless_bin)"
  [[ -n "$bin" ]] || return 0
  while IFS= read -r name; do
    e2e_route_remove_name "$bin" "$name"
  done <"$E2E_ROUTES_FILE"
  rm -f "$E2E_ROUTES_FILE"
}

# Teardown da sessão inteira (todos os workers): registros em .runs*/portless.routes
# + hostnames "*.<sessão>.localhost" que o proxy ainda conhece. Só toca em nomes da
# sessão atual, então um `--jobs N` de outra sessão seguindo em paralelo não é afetado.
e2e_routes_teardown_session() {
  [[ "$E2E_PORTLESS" == 1 ]] || return 0
  local bin name f
  bin="$(e2e_portless_bin)"
  [[ -n "$bin" ]] || return 0
  for f in "$E2E_ROOT"/.runs/portless.routes "$E2E_ROOT"/.runs/w*/portless.routes "$E2E_ROUTES_FILE"; do
    [[ -f "$f" ]] || continue
    while IFS= read -r name; do
      e2e_route_remove_name "$bin" "$name"
    done <"$f"
    rm -f "$f"
  done
  while IFS= read -r name; do
    e2e_route_remove_name "$bin" "$name"
  done < <("$bin" list --json 2>/dev/null | E2E_SESSION="$E2E_SESSION" python3 -c '
import json, os, sys
suffix = "." + os.environ["E2E_SESSION"] + ".localhost"
try:
    data = json.load(sys.stdin)
except Exception:
    data = {}
for route in data.get("routes", []):
    host = route.get("hostname", "")
    if host.endswith(suffix):
        print(host[: -len(".localhost")])
' 2>/dev/null || true)
}

# Origens aceitas pela API (CORS_ALLOWED_ORIGINS): loopback do worker (compat.), a
# URL pública do Flutter Web desta sessão (HTTPS do portless), o default histórico
# :3000 e o extra de `stack-up.sh --extra-origin`. Sem duplicatas.
e2e_cors_origins() {
  local -a list=(
    "http://localhost:$E2E_WEB_PORT"
    "http://127.0.0.1:$E2E_WEB_PORT"
    "$(e2e_web_url)"
    "http://localhost:3000"
    "http://127.0.0.1:3000"
  )
  local -a extra=()
  local origin out=()
  local -A seen=()
  if [[ -n "${E2E_CORS_EXTRA_ORIGINS:-}" ]]; then
    IFS=',' read -r -a extra <<<"$E2E_CORS_EXTRA_ORIGINS"
    list+=("${extra[@]}")
  fi
  for origin in "${list[@]}"; do
    origin="${origin// /}"
    [[ -n "$origin" && -z "${seen[$origin]:-}" ]] || continue
    seen[$origin]=1
    out+=("$origin")
  done
  (IFS=','; printf '%s\n' "${out[*]}")
}

# Saúde dos componentes desta stack (portless: a URL pública checa rota + proxy + app).
e2e_api_healthy()   { curl -fsS --max-time 3 "$(e2e_api_url)/actuator/health" >/dev/null 2>&1; }
e2e_proxy_healthy() { port_in_use "$E2E_PROXY_PORT"; }
e2e_web_healthy()   { curl -fsS --max-time 5 "$(e2e_web_url)" >/dev/null 2>&1; }

# Resolve modo/sessão e as portas desta stack no momento do source: qualquer script
# (inclusive os que não sobem componente) enxerga as MESMAS portas/rotas.
if e2e_portless_enabled; then
  E2E_PORTLESS=1
else
  _e2e_pl_rc=$?
  [[ $_e2e_pl_rc == 2 ]] && exit 2
  E2E_PORTLESS=0
  unset _e2e_pl_rc
fi
E2E_SESSION="$(e2e_session_id)"
if [[ -z "$E2E_SESSION" ]]; then
  echo "[portless] ERRO: E2E_SESSION_ID sanitizado ficou vazio; use [a-z0-9-]." >&2
  exit 2
fi
# Filhos (workers do run-suite, cenários, Maestro) herdam o modo/sessão resolvidos.
export E2E_PORTLESS E2E_SESSION E2E_WORKER
e2e_ports_ensure

# --- Ref da API / do front (api-start.sh --ref, web-start.sh --ref) ---------------
# api-start.sh/web-start.sh --ref gravam "$RUNS_DIR/<api|web>.worktree" (linha 1: repo
# base, linha 2: worktree detached, linha 3: SHA; a origem completa da API para religar
# fica em $RUNS_DIR/api.source). É a fonte da verdade sobre a ref em que o
# componente desta stack roda; api-stop.sh/web-stop.sh apagam o arquivo e o worktree.

# Repo base do componente (api -> API_DIR, web -> FRONT_DIR).
component_repo() {
  case "$1" in
    api) printf '%s\n' "${API_DIR:-}" ;;
    web) printf '%s\n' "${FRONT_DIR:-}" ;;
  esac
}

# Resolve <ref> em <repo> para um nome que `git worktree add --detach` aceita.
# Tenta a ref como veio e origin/<ref> (branch só remota). Quando as duas existem com
# SHAs diferentes (branch local atrasada ou adiantada), usa origin/<ref> e avisa no
# stderr: a matriz nunca roda código velho em silêncio. Imprime o nome resolvido;
# retorna 1 se nada resolver.
resolve_git_ref() {
  local ref="$1" repo="$2" local_sha remote_sha
  [[ -n "$repo" && -d "$repo" ]] || return 1
  local_sha="$(git -C "$repo" rev-parse --verify --quiet "${ref}^{commit}" 2>/dev/null || true)"
  remote_sha="$(git -C "$repo" rev-parse --verify --quiet "origin/${ref}^{commit}" 2>/dev/null || true)"
  if [[ -n "$local_sha" && -n "$remote_sha" && "$local_sha" != "$remote_sha" ]]; then
    echo "[ref] AVISO: '$ref' local (${local_sha:0:12}) difere de 'origin/$ref' (${remote_sha:0:12}) em $repo; usando origin/$ref." >&2
    printf 'origin/%s\n' "$ref"
  elif [[ -n "$local_sha" ]]; then
    printf '%s\n' "$ref"
  elif [[ -n "$remote_sha" ]]; then
    printf 'origin/%s\n' "$ref"
  else
    return 1
  fi
}

# SHA do commit de <ref> em <repo> (vazio se não resolver).
git_ref_sha() {
  git -C "$2" rev-parse --verify --quiet "${1}^{commit}" 2>/dev/null || true
}

# Imprime "<sha> <worktree>" do componente (api|web) desta stack ($RUNS_DIR) quando
# ele subiu com --ref; não imprime nada quando subiu sem ref.
component_running_ref() {
  local f="$RUNS_DIR/$1.worktree" wt sha
  [[ -f "$f" ]] || return 0
  wt="$(sed -n '2p' "$f")"
  [[ -n "$wt" && -d "$wt" ]] || return 0
  sha="$(git -C "$wt" rev-parse HEAD 2>/dev/null || true)"
  [[ -n "$sha" ]] && printf '%s %s\n' "$sha" "$wt"
  return 0
}

# SHA em uso pelo componente: o do worktree (--ref) ou o HEAD do checkout padrão
# (api: API_DIR, web: FRONT_DIR). Imprime "<sha> <origem>".
component_sha() {
  local comp="$1" running repo sha
  running="$(component_running_ref "$comp")"
  if [[ -n "$running" ]]; then
    printf '%s worktree:%s\n' "${running%% *}" "$(basename "${running#* }")"
    return 0
  fi
  repo="$(component_repo "$comp")"
  # API_DIR/FRONT_DIR vazio ou inexistente: nada (o doctor mostra "indisponível").
  [[ -n "$repo" && -d "$repo" ]] || return 0
  sha="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
  [[ -n "$sha" ]] && printf '%s checkout:%s(%s)\n' "$sha" "$repo" "$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  return 0
}

# Confere se o componente (api|web) desta stack roda no commit <want_sha> (de <ref>).
# Retorna 1 com mensagem quando roda em outra ref ou sem ref.
check_component_ref() {
  local comp="$1" label="$2" ref="$3" want_sha="$4" running sha wt name
  name="API"; [[ "$comp" == web ]] && name="front"
  running="$(component_running_ref "$comp")"
  if [[ -z "$running" ]]; then
    echo "[ref] ERRO $label: $name no ar SEM --ref (checkout de $(component_repo "$comp")), mas foi pedido --ref '$ref' (${want_sha:0:12})." >&2
    return 1
  fi
  sha="${running%% *}"; wt="${running#* }"
  if [[ "$sha" != "$want_sha" ]]; then
    echo "[ref] ERRO $label: $name no ar em ${sha:0:12} (worktree ${wt##*/}), mas foi pedido --ref '$ref' (${want_sha:0:12})." >&2
    return 1
  fi
  echo "[ref] $label: $name já na ref '$ref' (${sha:0:12})."
}

# Versão do Flyway aplicada no banco desta stack (maior version com success).
flyway_version() {
  e2e_psql -tAc "SELECT COALESCE(MAX(version::int)::text, '') FROM flyway_schema_history WHERE success AND version ~ '^[0-9]+$';" 2>/dev/null || true
}

# Força o estado da sessão do Fake WAHA (POST /_mock/state). E2E_WAHA_START_STATUS
# sozinho não basta: a sessão do mock nasce inexistente (exists=false/STOPPED).
waha_mock_apply_status() {
  local status="$1"
  if curl -fsS --max-time 5 -X POST -H 'Content-Type: application/json' \
    -d "{\"status\":\"$status\"}" "http://$E2E_WAHA_HOST:$E2E_WAHA_PORT/_mock/state" >/dev/null; then
    echo "[waha] status da sessão aplicado: $status."
  else
    echo "[waha] ERRO: falha ao aplicar status $status em /_mock/state." >&2
    return 1
  fi
}
