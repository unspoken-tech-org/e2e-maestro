# AGENTS.md — Stack E2E (`workshop-e2e-stack`)

Stack E2E local (PostgreSQL `tmpfs`, gateway S3 de fotos, API Spring Boot, proxy de falhas e Fake WAHA) usada pelo Patrol em `flutter-workshop-front/scripts/patrol/` e por verificações de API. O repositório não contém mais flows nem runtime Maestro.

## Essential Commands

- Subir DB tmpfs + gateway S3: `bash workshop-e2e-stack/scripts/db-up.sh`
- Subir API (Flyway aplica migrations; `--ref <branch|tag|sha>` usa worktree temporária): `bash workshop-e2e-stack/scripts/api-start.sh`
- Semear dados base / cenário: `bash workshop-e2e-stack/scripts/db-seed.sh --reset`
- Subir o proxy de falhas: `bash workshop-e2e-stack/scripts/proxy-start.sh`
- Diagnóstico read-only da stack: `bash workshop-e2e-stack/scripts/doctor.sh [--context-only|--backend-only]`
- Subir/derrubar a stack completa: `bash workshop-e2e-stack/scripts/stack-up.sh [--branch <ref>] [--waha mock|real]` / `bash workshop-e2e-stack/scripts/stack-down.sh`
- Ligar/desligar WhatsApp automático (Fake WAHA) para o grupo `commercial_whatsapp`: `bash workshop-e2e-stack/scripts/waha-group.sh up|down|status`
- Inspecionar/limpar processos da stack: `bash workshop-e2e-stack/scripts/stack-procs.sh list|kill --all`
- Restaurar o proxy após uma falha: `bash workshop-e2e-stack/scripts/proxy-mode.sh pass`
- Cliente HTTP autenticado / SQL: `bash workshop-e2e-stack/scripts/api.sh GET /v1/customers/lookup?q=AP-0001` / `bash workshop-e2e-stack/scripts/sql.sh "SELECT ..."`
- Inspecionar tráfego e logs: `bash workshop-e2e-stack/scripts/trace.sh [--errors]` / `bash workshop-e2e-stack/scripts/api-log.sh [--errors]`

## Critical Rules

- **Patrol é o runner:** testes E2E vivem em `flutter-workshop-front/scripts/patrol/`; rode `E2E_DIR=<caminho>/workshop-e2e-stack bash scripts/patrol/run.sh ...` de dentro do front.
- **Patrol paralelo (Linux):** `E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux --jobs 3 [grupos...]`; só `db-up.sh` no ar, 3 GB livres por worker (N=1..3), recomendado `--jobs 3` na suíte completa, logs em `flutter-workshop-front/build/patrol/w<k>/`. Detalhes e comandos de parada: [docs/quickstart.md](docs/quickstart.md).
- **Proxy sempre em `pass`:** após qualquer modo de falha (`502`, `403html`, `403json`, `403revoked`, `refresh400`), restaure `proxy-mode.sh pass`.
- **Chaves sintéticas:** nunca use chaves reais de QA/PRD; `.env` local é ignorado e os defaults estão em `.env.example`. Nunca commite `.env`/`.runs`.
- **Isolamento:** `E2E_USE_PORTLESS=1` (default quando `portless` está no `PATH`) usa portas efêmeras/rotas por sessão; use `E2E_SESSION_ID` ou `E2E_RUNS_DIR` para stacks paralelas. Opt-out `E2E_USE_PORTLESS=0`.
- **WhatsApp:** Fake WAHA/WAHA real escutam só `127.0.0.1:${E2E_WAHA_PORT:-3010}`; WAHA real exige trava de dev (`--whatsapp-redirect-to` ou `--whatsapp-allowlist`).
- **Git e deploy:** siga [workshop-coord/GIT_AND_DEPLOY.md](../workshop-coord/GIT_AND_DEPLOY.md) e [workshop-coord/templates/commits.md](../workshop-coord/templates/commits.md).

## Read On Demand

| Antes de... | Leia |
| :--- | :--- |
| subir/derrubar a stack e rodar o Patrol | [docs/quickstart.md](docs/quickstart.md) |
| configurar DB, S3, API, proxy, `--ref` ou inspecionar logs | [docs/backend-setup.md](docs/backend-setup.md) |
| gerenciar seeds, cenários e migrations Flyway | [docs/data-strategy.md](docs/data-strategy.md) |
| usar `stack-up.sh`/`stack-down.sh`, `stack-procs.sh` ou WAHA mock/real | [docs/stack-waha.md](docs/stack-waha.md) |
| planejar trabalho E2E no workspace | [../workshop-coord/PLANE_WORKFLOW.md](../workshop-coord/PLANE_WORKFLOW.md) |
