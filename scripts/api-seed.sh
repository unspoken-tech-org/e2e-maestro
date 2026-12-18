#!/usr/bin/env bash
# api.sh para os cenários: antes de um corpo com `typeBrandModel`, garante que o tipo, a
# marca e o modelo existem no catálogo (POST /v1/type, /v1/brand e /v1/model, idempotentes
# por name_key). Desde a Opção B (A1/WORKS-163), POST /v1/service-orders e PATCH
# /v1/customer-devices não criam itens do catálogo e respondem 400 a nomes inexistentes.
# Uso: o mesmo de api.sh.
set -euo pipefail
S="$(cd "$(dirname "$0")" && pwd)"
body=${3:-}
if [[ "$body" == *typeBrandModel* ]]; then
  while IFS=$'\t' read -r path field value; do
    [[ -n "$value" ]] || continue
    bash "$S/api.sh" POST "$path" "$(python3 -c 'import json,sys;print(json.dumps({sys.argv[1]:sys.argv[2]}))' "$field" "$value")" >/dev/null
  done < <(python3 -c '
import json, sys
def find(node):
    if isinstance(node, dict):
        if isinstance(node.get("typeBrandModel"), dict):
            yield node["typeBrandModel"]
        for value in node.values():
            yield from find(value)
    elif isinstance(node, list):
        for value in node:
            yield from find(value)
for tbm in find(json.loads(sys.argv[1])):
    for path, field in (("/v1/type", "type"), ("/v1/brand", "brand"), ("/v1/model", "model")):
        value = (tbm.get(field) or "").strip()
        if value:
            print(f"{path}\t{field}\t{value}")
' "$body")
fi
exec bash "$S/api.sh" "$@"
