# AGENTS.md — E2E Stack (`workshop-e2e-stack`)

Local E2E stack (`tmpfs` PostgreSQL, S3 photo gateway, Spring Boot API, fault proxy, and Fake WAHA) used by Patrol in `flutter-workshop-front/scripts/patrol/` and API verifications. This repo no longer contains Maestro flows or runtime.

## Essential Commands

- Start tmpfs DB + S3 gateway: `bash workshop-e2e-stack/scripts/db-up.sh`
- Start API (Flyway runs migrations; `--ref <branch|tag|sha>` uses a temporary worktree): `bash workshop-e2e-stack/scripts/api-start.sh`
- Seed base data / scenario: `bash workshop-e2e-stack/scripts/db-seed.sh --reset`
- Start fault proxy: `bash workshop-e2e-stack/scripts/proxy-start.sh`
- Read-only stack health check: `bash workshop-e2e-stack/scripts/doctor.sh [--context-only|--backend-only]`
- Bring full stack up / down: `bash workshop-e2e-stack/scripts/stack-up.sh [--branch <ref>] [--waha mock|real]` / `bash workshop-e2e-stack/scripts/stack-down.sh`
- Start/stop Fake WAHA for `commercial_whatsapp`: `bash workshop-e2e-stack/scripts/waha-group.sh up|down|status`
- Inspect/kill stack processes: `bash workshop-e2e-stack/scripts/stack-procs.sh list|kill --all`
- Restore proxy after fault injection: `bash workshop-e2e-stack/scripts/proxy-mode.sh pass`
- Authenticated HTTP / SQL client: `bash workshop-e2e-stack/scripts/api.sh GET /v1/customers/lookup?q=AP-0001` / `bash workshop-e2e-stack/scripts/sql.sh "SELECT ..."`
- Inspect traffic and API logs: `bash workshop-e2e-stack/scripts/trace.sh [--errors]` / `bash workshop-e2e-stack/scripts/api-log.sh [--errors]`
- Start Android AVD or validate a physical device (`--device <serial>`) for Patrol Android: `bash workshop-e2e-stack/scripts/android-emu.sh up|status|down|capture-failure` (see [docs/quickstart.md](docs/quickstart.md))

## Critical Rules

- **Patrol is the runner:** E2E tests live in `flutter-workshop-front/patrol_test/` (authoring rules, `impacted.sh`, and `check-ids.sh` live in `flutter-workshop-front/patrol_test/AGENTS.md`); run `E2E_DIR=<path>/workshop-e2e-stack bash scripts/patrol/run.sh ...` from the frontend repo.
- **Parallel Patrol (Linux):** `E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux --jobs 3 [groups...]`; only `db-up.sh` up, 3 GB free RAM per worker (`N=1..3`), `--jobs 3` recommended for the full suite, logs in `flutter-workshop-front/build/patrol/w<k>/`. Stop-command warnings: [docs/quickstart.md](docs/quickstart.md).
- **Keep proxy in `pass`:** after any fault mode (`502`, `403html`, `403json`, `403revoked`, `refresh400`), restore `proxy-mode.sh pass`.
- **Synthetic keys only:** never use real QA/PRD keys; local `.env` is gitignored and defaults live in `.env.example`. Never commit `.env` or `.runs`.
- **Android `--device`:** `android-emu.sh` never starts, kills, or changes settings of a physical device; only managed AVDs (`MANAGED_EMU=1`) are shut down, and device state is only touched via `adb reverse`.
- **Isolation:** `E2E_USE_PORTLESS=1` (default when `portless` is on `PATH`) allocates per-session routes/ports; set `E2E_SESSION_ID` or `E2E_RUNS_DIR` for parallel stacks (`E2E_USE_PORTLESS=0` to opt out).
- **WhatsApp:** Fake WAHA / real WAHA bind only `127.0.0.1:${E2E_WAHA_PORT:-3010}`; real WAHA requires dev safety lock (`--whatsapp-redirect-to` or `--whatsapp-allowlist`).
- **Git & Human Gates:** Follow [workshop-coord/GIT_AND_DEPLOY.md](../workshop-coord/GIT_AND_DEPLOY.md) and [workshop-coord/templates/commits.md](../workshop-coord/templates/commits.md).

## Read On Demand

| Before you... | Read |
| :--- | :--- |
| start/stop the stack and run Patrol | [docs/quickstart.md](docs/quickstart.md) |
| configure DB, S3, API, proxy, `--ref`, or inspect logs | [docs/backend-setup.md](docs/backend-setup.md) |
| manage seeds, scenarios, and Flyway migrations | [docs/data-strategy.md](docs/data-strategy.md) |
| use `stack-up.sh`/`stack-down.sh`, `stack-procs.sh`, or WAHA mock/real | [docs/stack-waha.md](docs/stack-waha.md) |
| plan E2E work in the workspace | [../workshop-coord/PLANE_WORKFLOW.md](../workshop-coord/PLANE_WORKFLOW.md) |
