#!/usr/bin/env bash
# Garante (de forma idempotente) o bucket das fotos da OS no gateway S3-compatível já
# em execução, para um worker isolado (e2e-photos-w<k>) sem tocar nos buckets dos
# outros. O isolamento das fotos segue o do banco: um container para todos, um bucket
# por worker.
#
# Uso:
#   bash workshop-e2e-stack/scripts/s3-bucket.sh              # bucket do worker atual (E2E_S3_BUCKET)
#   bash workshop-e2e-stack/scripts/s3-bucket.sh e2e-photos-w2
#   E2E_S3_ACCESS_KEY=... E2E_S3_SECRET_KEY=... bash workshop-e2e-stack/scripts/s3-bucket.sh
#
# Nunca remove bucket nem objeto: se o bucket já existe, apenas informa e sai com 0.
set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

usage() {
  cat >&2 <<'EOF'
Uso: bash workshop-e2e-stack/scripts/s3-bucket.sh [bucket...]

Cria (idempotente) os buckets no gateway S3 dos testes E2E. Sem argumentos usa
E2E_S3_BUCKET (default e2e-photos-w<E2E_WORKER>). Nunca remove nada.

Variáveis: E2E_S3_HOST/E2E_S3_PORT/E2E_S3_REGION/E2E_S3_ACCESS_KEY/E2E_S3_SECRET_KEY
           (lib.sh/.env), E2E_S3_BUCKET (bucket default).
EOF
  exit 2
}

case "${1:-}" in
  -h|--help) usage ;;
esac

BUCKETS=("$@")
[[ ${#BUCKETS[@]} -gt 0 ]] || BUCKETS=("$E2E_S3_BUCKET")

for bucket in "${BUCKETS[@]}"; do
  if [[ ! "$bucket" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]]; then
    echo "[s3-bucket] ERRO: nome inválido '$bucket' (3..63 caracteres [a-z0-9.-])." >&2
    exit 2
  fi
done

# O gateway pode estar subindo (docker compose up -d --wait só espera o container
# rodando): tenta por até 30 s antes de desistir.
s3_ready=0
for _ in $(seq 1 60); do
  if e2e_s3_healthy; then
    s3_ready=1
    break
  fi
  sleep 0.5
done
if (( s3_ready == 0 )); then
  echo "[s3-bucket] ERRO: gateway S3 inacessível em $(e2e_s3_endpoint)." >&2
  echo "[s3-bucket]       Suba o container primeiro: bash workshop-e2e-stack/scripts/db-up.sh" >&2
  exit 1
fi

for bucket in "${BUCKETS[@]}"; do
  code="$(e2e_s3_curl PUT "/$bucket")"
  case "$code" in
    200|201)
      echo "[s3-bucket] bucket '$bucket' criado em $(e2e_s3_endpoint)." ;;
    409)
      echo "[s3-bucket] bucket '$bucket' já existe em $(e2e_s3_endpoint) — nada a fazer." ;;
    *)
      echo "[s3-bucket] ERRO: PUT /$bucket -> HTTP ${code:-<sem resposta>}" >&2
      exit 1 ;;
  esac
done

echo "[s3-bucket] para usar este bucket: APP_PHOTOS_STORAGE_BUCKET=<bucket> (api-start.sh já exporta)."
