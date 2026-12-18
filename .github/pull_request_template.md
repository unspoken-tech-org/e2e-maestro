## Work Item

WORKS-xx

## Summary

<!-- What changed and why, in 1–3 lines. -->

## Stack Changes

<!-- Scripts, stack components (DB/S3/API/proxy/WAHA) or scenarios changed. -->

## How to Test

- [ ] `bash -n` e `shellcheck` nos scripts alterados
- [ ] `bash workshop-e2e-stack/scripts/doctor.sh` (stack pronta)
- [ ] Testes offline do harness: `bash workshop-e2e-stack/scripts/tests/test-waha-stack.sh` / `test-waha-teardown.sh` / `test-waha-real-stack.sh` / `test-portless.sh`
- [ ] Patrol: `E2E_DIR=<caminho>/workshop-e2e-stack bash flutter-workshop-front/scripts/patrol/run.sh <linux|web> <grupos>`

## Agent Metadata

- Agent: <!-- e.g. pi:deepseek-v4.1 | claude-code:opus-5.5 | antigravity:gemini-4-neon -->
- Summary: <!-- 1-line summary of what changed -->
