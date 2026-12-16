#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

docker compose --progress=plain -p workshop-e2e-stack -f "$E2E_ROOT/db/compose.e2e.yml" up -d --wait
echo "[db] Postgres E2E pronto em $E2E_DB_HOST:$E2E_DB_PORT ($E2E_DB_NAME, tmpfs)."

# Gateway S3 das fotos da OS (F2/WORKS-118): o mesmo container para todos os workers,
# um bucket por worker (e2e-photos-w<k>). Fora do compose para não depender de
# healthcheck do gateway (a imagem só tem busybox).
if [[ "$E2E_PHOTOS_STORAGE" == "1" ]]; then
  bash "$E2E_ROOT/scripts/s3-bucket.sh" "$E2E_S3_BUCKET"
  echo "[db] Gateway S3 das fotos pronto em $(e2e_s3_endpoint) (bucket $E2E_S3_BUCKET, tmpfs)."
else
  echo "[db] E2E_PHOTOS_STORAGE=0: gateway S3 das fotos não é preparado (API sobe sem storage)."
fi
