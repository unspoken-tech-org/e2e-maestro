## Work Item

WORKS-xx

## Summary

<!-- What changed and why, in 1–3 lines. -->

## Stack Changes

<!-- Scripts, stack components (DB/S3/API/proxy/WAHA) or scenarios changed. -->

## How to Test

- [ ] `bash -n` e `shellcheck` nos scripts alterados
- [ ] `bash e2e-maestro/scripts/doctor.sh` (stack pronta)
- [ ] Testes offline do harness: `bash e2e-maestro/scripts/tests/test-waha-stack.sh` / `test-waha-teardown.sh` / `test-waha-real-stack.sh` / `test-portless.sh`
- [ ] Patrol: `E2E_DIR=<caminho>/e2e-maestro bash flutter-workshop-front/scripts/patrol/run.sh <linux|web> <grupos>`
