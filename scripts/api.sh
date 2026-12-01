#!/usr/bin/env bash
# Cliente mínimo da API E2E para preparar massa por cenário (regra: dados sob demanda).
# Usa uma chave ADMIN dedicada ("e2e-scenario-data", criada na primeira chamada) para não
# invalidar o token da sessão web, que usa E2E_ADMIN_API_KEY.
# Uso:
#   api.sh GET  /v1/customers/lookup?q=AP-0001
#   api.sh POST /v1/service-orders '{"...": "..."}'
#   api.sh PATCH /v1/service-orders/12/status '{"status":"ENTREGUE"}'
# Imprime o corpo da resposta; sai com erro se o status HTTP >= 400.
set -euo pipefail
source "$(dirname "$0")/lib.sh"

[[ $# -ge 2 ]] || { sed -n 2,9p "$0"; exit 1; }
method=$1 path=$2 body=${3:-}
base="http://127.0.0.1:${E2E_API_PORT:-8085}"
state_dir="$RUNS_DIR"
key_file="$state_dir/scenario-api-key" token_file="$state_dir/scenario-api-token"
mkdir -p "$state_dir"

key_exists() {
  [[ -s $key_file ]] || return 1
  local n
  n=$(bash "$(dirname "$0")/sql.sh" "select count(*) from api_keys where client_name='e2e-scenario-data' and active" 2>/dev/null | grep -Eo '^ *[0-9]+' | tr -d ' ' | head -1)
  [[ ${n:-0} -gt 0 ]]
}

# Cria/reaproveita a chave ADMIN de cenário. Só é chamada quando não há token válido em disco
# (primeira chamada, banco resetado) ou após um 401/403 — nunca por requisição.
ensure_key() {
  key_exists && return 0
  local key
  key="e2e-scenario-$(python3 -c 'import secrets;print(secrets.token_hex(16))')"
  bash "$(dirname "$0")/keygen.sh" --role ADMIN --name e2e-scenario-data --key "$key" >/dev/null
  printf '%s' "$key" >"$key_file"
  rm -f "$token_file"
}

fetch_token() {
  ensure_key
  curl -sf -X POST "$base/api/auth/token" -H "X-API-Key: $(cat "$key_file")" \
    -H 'Content-Type: application/json' -d '{"appVersion":"e2e-scenario"}' |
    python3 -c 'import json,sys;print(json.load(sys.stdin)["accessToken"])' >"$token_file"
}

call() {
  local args=(-s -o "$state_dir/scenario-api-body" -w '%{http_code}' -X "$method" "$base$path"
    -H "Authorization: Bearer $(cat "$token_file")" -H 'Content-Type: application/json')
  [[ -n $body ]] && args+=(-d "$body")
  curl "${args[@]}"
}

[[ -s $token_file ]] || fetch_token
code=$(call)
if [[ $code == 401 || $code == 403 ]]; then
  # Token expirado ou chave ausente do banco (db-seed.sh --reset apaga o token): descarta o
  # token, refaz a chave + token e repete a chamada uma única vez.
  rm -f "$token_file"
  fetch_token
  code=$(call)
fi
cat "$state_dir/scenario-api-body"; echo
[[ $code -lt 400 ]] || { echo "[api] $method $path -> HTTP $code" >&2; exit 1; }
