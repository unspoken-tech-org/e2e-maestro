#!/usr/bin/env bash
# Diagnóstico read-only da stack E2E (DB, Flyway, seed, API key, API, Proxy).
# Nunca altera estado e nunca chama /api/auth/token (preserva token_version da sessão web).
#
# Uso:
#   bash workshop-e2e-stack/scripts/doctor.sh
#   bash workshop-e2e-stack/scripts/doctor.sh --context-only   # só cabeçalho + contexto efetivo
#   bash workshop-e2e-stack/scripts/doctor.sh --backend-only
#   E2E_RUNS_DIR=.runs/w2 E2E_DB_NAME=workshop_db_w2 E2E_S3_BUCKET=e2e-photos-w2 \
#   E2E_API_PORT=8095 E2E_PROXY_PORT=8096 E2E_WEB_PORT=3002 \
#     bash workshop-e2e-stack/scripts/doctor.sh
set -euo pipefail

# Estritamente read-only: nunca cria $RUNS_DIR nem grava/altera ports.env no source de lib.sh.
# shellcheck disable=SC2034 # lida por lib.sh durante o source
E2E_LIB_READONLY=1
# shellcheck source=scripts/lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

BACKEND_ONLY=false
CONTEXT_ONLY=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --backend-only)
      BACKEND_ONLY=true
      shift
      ;;
    --context-only)
      CONTEXT_ONLY=true
      shift
      ;;
    -h|--help)
      sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Flag desconhecida: $1 (use --backend-only, --context-only ou --help)" >&2
      exit 2
      ;;
  esac
done

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

ok()   { echo "[OK]   $*"; PASS_COUNT=$((PASS_COUNT + 1)); }
warn() { echo "[WARN] $*"; WARN_COUNT=$((WARN_COUNT + 1)); }
fail() { echo "[FAIL] $*"; FAIL_COUNT=$((FAIL_COUNT + 1)); }

check_managed_process() {
  local label="$1"
  local pid_file="$2"
  local port="$3"
  local start_hint="$4"

  if [[ -f "$pid_file" ]]; then
    local pid
    pid="$(cat "$pid_file")"
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      if port_in_use "$port"; then
        ok "$label rodando (pid=$pid, porta :$port)"
        return 0
      else
        fail "$label com processo vivo (pid=$pid), mas porta :$port não está escutando"
        return 1
      fi
    else
      fail "$label com PID obsoleto em $pid_file (pid=${pid:-vazio}); limpe/reinicie com: $start_hint"
      return 1
    fi
  fi

  if port_in_use "$port"; then
    warn "$label escutando na porta :$port sem $pid_file (instância externa a $RUNS_DIR)"
    return 0
  fi

  fail "$label não está rodando na porta :$port (inicie com: $start_hint)"
  return 1
}

echo "=== workshop-e2e-stack doctor (read-only) ==="
echo "RUNS_DIR=$RUNS_DIR | DB=$E2E_DB_HOST:$E2E_DB_PORT/$E2E_DB_NAME | API=:$E2E_API_PORT | PROXY=:$E2E_PROXY_PORT | S3=$(e2e_s3_endpoint)/$E2E_S3_BUCKET"

# Contexto efetivo da stack: o que os checks abaixo vão ASSUMIR. Tudo aqui é
# leitura de env/arquivo — nenhuma conexão em DB/API/Proxy.

print_stack_context() {
  local proxy_url
  proxy_url="$(e2e_proxy_url)"
  echo "--- contexto efetivo da stack ---"
  echo "SESSION=${E2E_SESSION:-<vazio>} | PORTLESS=${E2E_PORTLESS:-0} | WORKER=${E2E_WORKER:-1}"
  echo "API_URL=$(e2e_api_url) | PROXY_URL=$proxy_url"
}

print_stack_context

# Diagnóstico rápido (e base dos testes offline): cabeçalho + contexto, sem tocar em
# DB/API/Proxy/Web. Sai 0 mesmo com a stack toda parada — é só leitura de ambiente.
if [[ "$CONTEXT_ONLY" == "true" ]]; then
  exit 0
fi

# 1) Configuração local (.env e chave admin)
if [[ -f "$E2E_ROOT/.env" ]]; then
  ok "configuração carregada de workshop-e2e-stack/.env"
else
  warn "workshop-e2e-stack/.env não encontrado (usando fallback .env.example)"
fi

if [[ -n "${E2E_ADMIN_API_KEY:-}" ]]; then
  ok "E2E_ADMIN_API_KEY configurada no ambiente/.env"
else
  fail "E2E_ADMIN_API_KEY não definida em workshop-e2e-stack/.env"
fi

# 2) PostgreSQL + Flyway + Seed + Auth read-only
DB_UP=false
if e2e_psql -tAc "SELECT 1;" >/dev/null 2>&1; then
  ok "PostgreSQL acessível em $E2E_DB_HOST:$E2E_DB_PORT/$E2E_DB_NAME"
  DB_UP=true
else
  fail "PostgreSQL inacessível em $E2E_DB_HOST:$E2E_DB_PORT/$E2E_DB_NAME (inicie com: bash workshop-e2e-stack/scripts/db-up.sh)"
fi

if [[ "$DB_UP" == "true" ]]; then
  HAS_FLYWAY="$(e2e_psql -tAc "SELECT to_regclass('public.flyway_schema_history') IS NOT NULL;" 2>/dev/null || echo "f")"
  if [[ "$HAS_FLYWAY" == "t" ]]; then
    DB_MIGRATION="$(e2e_psql -tAc "SELECT COALESCE((SELECT version FROM flyway_schema_history WHERE success = true AND version IS NOT NULL ORDER BY installed_rank DESC LIMIT 1), '0');" 2>/dev/null || echo "0")"
    if [[ -f "$E2E_ROOT/db/metadata.env" ]]; then
      # shellcheck source=/dev/null
      source "$E2E_ROOT/db/metadata.env"
      if [[ -n "${LAST_MIGRATION:-}" && "$DB_MIGRATION" != "$LAST_MIGRATION" ]]; then
        warn "Flyway em V${DB_MIGRATION}, diferente de db/metadata.env (${PROD_TAG:-?}/V${LAST_MIGRATION})"
      else
        ok "Flyway em V${DB_MIGRATION} (alinhado com db/metadata.env)"
      fi
    else
      ok "Flyway em V${DB_MIGRATION}"
    fi
  else
    fail "tabela flyway_schema_history ausente (suba a API primeiro para aplicar migrations)"
  fi

  HAS_SEED="$(e2e_psql -tAc "SELECT CASE WHEN to_regclass('public.types') IS NOT NULL AND to_regclass('public.customers') IS NOT NULL THEN (EXISTS (SELECT 1 FROM types LIMIT 1) OR EXISTS (SELECT 1 FROM customers LIMIT 1)) ELSE false END;" 2>/dev/null || echo "f")"
  if [[ "$HAS_SEED" == "t" ]]; then
    ok "seed base presente no banco"
  else
    fail "seed base ausente (rode: bash workshop-e2e-stack/scripts/db-seed.sh --reset)"
  fi

  if [[ -n "${E2E_ADMIN_API_KEY:-}" ]]; then
    HAS_API_KEYS="$(e2e_psql -tAc "SELECT to_regclass('public.api_keys') IS NOT NULL;" 2>/dev/null || echo "f")"
    if [[ "$HAS_API_KEYS" == "t" ]]; then
      KEY_HASH="$(printf '%s' "$E2E_ADMIN_API_KEY" | sha256sum | awk '{print $1}')"
      # boolean concatenado com texto vira true/false (não t/f): normaliza com CASE.
      KEY_ROW="$(e2e_psql -tAc "SELECT client_name || '|' || role || '|' || CASE WHEN active THEN 't' ELSE 'f' END FROM api_keys WHERE key_value = '$KEY_HASH' LIMIT 1;" 2>/dev/null || true)"
      if [[ -n "$KEY_ROW" ]]; then
        IFS='|' read -r k_client k_role k_active <<< "$KEY_ROW"
        if [[ "$k_active" == "t" ]]; then
          ok "E2E_ADMIN_API_KEY válida no banco (read-only: client='${k_client}', role=${k_role})"
        else
          fail "E2E_ADMIN_API_KEY encontrada em api_keys, mas inativa (client='${k_client}')"
        fi
      else
        fail "E2E_ADMIN_API_KEY não encontrada em api_keys (rode: bash workshop-e2e-stack/scripts/db-seed.sh --reset)"
      fi
    else
      fail "tabela api_keys ausente no banco"
    fi
  fi
fi

# 2b) Gateway S3-compatível das fotos da OS (F2/WORKS-118). A API sobe com
# app.photos.storage.enabled=true apontando para o bucket deste worker; sem o gateway
# toda operação de foto responde 502 photo-storage.unavailable.
if [[ "$E2E_PHOTOS_STORAGE" == "1" ]]; then
  if e2e_s3_healthy; then
    ok "gateway S3 das fotos acessível em $(e2e_s3_endpoint)"
    if e2e_s3_bucket_exists "$E2E_S3_BUCKET"; then
      ok "bucket '$E2E_S3_BUCKET' presente no gateway S3"
    else
      fail "bucket '$E2E_S3_BUCKET' ausente no gateway S3 (crie com: bash workshop-e2e-stack/scripts/db-up.sh)"
    fi
  else
    fail "gateway S3 das fotos inacessível em $(e2e_s3_endpoint) (suba com: bash workshop-e2e-stack/scripts/db-up.sh)"
  fi
else
  echo "[INFO] E2E_PHOTOS_STORAGE=0: a API sobe sem storage de fotos (operações de foto -> 502)."
fi

# 3) API Spring Boot
API_RUNNING=false
if check_managed_process "API" "$RUNS_DIR/api.pid" "$E2E_API_PORT" "bash workshop-e2e-stack/scripts/api-start.sh"; then
  API_RUNNING=true
fi

# SHA em uso: worktree do --ref (api.worktree/web.worktree) ou HEAD do checkout padrão.
print_component_sha() {
  local label="$1" comp="$2" info
  info="$(component_sha "$comp")"
  if [[ -n "$info" ]]; then
    echo "[INFO] $label em uso: ${info%% *} (${info#* })"
  else
    echo "[INFO] $label em uso: indisponível (sem worktree --ref e repo '$(component_repo "$comp")' vazio, inexistente ou fora do git)"
  fi
}
print_component_sha "API" api

if [[ "$API_RUNNING" == "true" ]]; then
  HEALTH_BODY="$(curl -fsS --max-time 3 "http://127.0.0.1:$E2E_API_PORT/actuator/health" 2>/dev/null || true)"
  if [[ "$HEALTH_BODY" == *'"status":"UP"'* || "$HEALTH_BODY" == *'"status": "UP"'* ]]; then
    ok "API /actuator/health respondeu UP"
  else
    fail "API /actuator/health não respondeu UP em http://127.0.0.1:$E2E_API_PORT/actuator/health"
  fi
fi

# 4) Proxy (pulados com --backend-only)
if [[ "$BACKEND_ONLY" == "false" ]]; then
  PROXY_RUNNING=false
  if check_managed_process "Proxy" "$RUNS_DIR/proxy.pid" "$E2E_PROXY_PORT" "bash workshop-e2e-stack/scripts/proxy-start.sh"; then
    PROXY_RUNNING=true
  fi

  PROXY_MODE="pass"
  if [[ -f "$RUNS_DIR/proxy.mode" ]]; then
    PROXY_MODE="$(tr -d '[:space:]' < "$RUNS_DIR/proxy.mode")"
  fi
  if [[ "$PROXY_MODE" != "pass" ]]; then
    fail "Proxy preso em modo '$PROXY_MODE' (restaure com: bash workshop-e2e-stack/scripts/proxy-mode.sh pass)"
  elif [[ "$PROXY_RUNNING" == "true" ]]; then
    ok "Proxy em modo 'pass'"
  fi

  if [[ "$PROXY_RUNNING" == "true" && "$PROXY_MODE" == "pass" ]]; then
    PROXY_HEALTH="$(curl -fsS --max-time 3 "http://127.0.0.1:$E2E_PROXY_PORT/actuator/health" 2>/dev/null || true)"
    if [[ "$PROXY_HEALTH" == *'"status":"UP"'* || "$PROXY_HEALTH" == *'"status": "UP"'* ]]; then
      ok "Proxy encaminhando /actuator/health -> API UP"
    else
      fail "Proxy não encaminhou /actuator/health em http://127.0.0.1:$E2E_PROXY_PORT/actuator/health"
    fi
  fi
else
  echo "[INFO] --backend-only ativo: checks de Proxy ignorados."
fi

echo "=== resumo: ${PASS_COUNT} OK, ${WARN_COUNT} WARN, ${FAIL_COUNT} FAIL ==="
if (( FAIL_COUNT > 0 )); then
  exit 1
fi
exit 0
