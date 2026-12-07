# AGENTS.md — E2E Test Suite (`e2e-maestro`)

Decoupled Maestro + Flutter Web E2E suite against the real `workshop_rest_api` and isolated `tmpfs` PostgreSQL.

## Essential Commands

Run from the workspace root (`workshop-fe-be`):

- Validate scripts, flow lint & unit tests: `bash e2e-maestro/scripts/check-e2e.sh`
- Check stack readiness (read-only): `bash e2e-maestro/scripts/doctor.sh [--backend-only]`
- Quick sanity (5 high-coverage flows): `bash e2e-maestro/scripts/run-suite.sh smoke`
- Select impacted groups for a sub-PR: `bash e2e-maestro/scripts/e2e-impactado.sh --range origin/main..HEAD --api ../workshop_rest_api --groups-only`
- Run groups / parallel workers (requires Worker 1 up first): `bash e2e-maestro/scripts/run-suite.sh [--jobs 4] <groups>`
- Run a single flow (always via wrapper): `bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/<flow>.yaml`
- Reset data (same schema) vs recreate DB (different migrations): `db-seed.sh --reset` / `db-recreate.sh`
- Failure triage (1 command): `bash e2e-maestro/scripts/triage.sh` (then `trace.sh`, `api-log.sh`)

## Critical Rules

- **Sequential per stack with default key:** `AuthService.authenticate` increments `token_version` even for `ADMIN` keys. Never run two flows concurrently on the same stack/DB with `E2E_ADMIN_API_KEY`; use `run-suite.sh --jobs N` or dedicated keys via `scripts/keygen.sh`.
- **Proxy reset:** After changing proxy mode (`502`, `403html`, `403json`, `refresh400`), restore `bash e2e-maestro/scripts/proxy-mode.sh pass`.
- **Context economy on failures:** Never read raw `.runs/proxy-trace.jsonl`, `maestro.log`, `commands.json`, full `.runs/api.log`, or `.runs/web.log` (only check `web.log` if `web-start.sh` failed to boot). Use `triage.sh` → `trace.sh` → `api-log.sh`.
- **Suite failures:** Do not abort or auto-fix mid-suite. Finish all requested flows, run lean triage, and report each failure with its likely cause for user decision.
- **WhatsApp:** Fake WAHA/real WAHA bind only `127.0.0.1:${E2E_WAHA_PORT:-3010}`; real WAHA always with a dev lock (`--whatsapp-redirect-to`/`--whatsapp-allowlist`).
- **Stack defaults & isolation:** `E2E_WEB_MODE=profile` (SHA-cached static build + `window.__E2E_CONFIG__`; opt-out `E2E_WEB_MODE=dev`) and `portless` HTTPS (`https://w<k>-<svc>.<session>.localhost`; opt-out `E2E_USE_PORTLESS=0`) are on by default. Override checkouts with `API_DIR`/`FRONT_DIR` and isolate parallel sessions with `E2E_SESSION_ID`.
- **Flow lint & focus flakes:** `check-e2e.sh` enforces command/timeout caps, `id:` taps, and justification comments (`# PERSISTENCE_RELOAD:`, `# BUSINESS_RULE:`); never add new violations to `scripts/lint-allowlist.tsv`. If a flow hits `no focused element`, test with `MAESTRO_WEB_POINTER_MOVE_MODE=fixed` before changing the flow.
- **Security & Git:** Never use real QA/PRD keys or commit `.env`/`.runs/`. Follow [workshop-coord/GIT_AND_DEPLOY.md](../workshop-coord/GIT_AND_DEPLOY.md).

## Read On Demand

| Before you... | Read |
| :--- | :--- |
| boot/teardown the stack from scratch | [docs/quickstart.md](docs/quickstart.md) |
| choose impact groups, run `smoke`, or parallel workers (`--jobs`) | [docs/suite-paralela.md](docs/suite-paralela.md) |
| configure DB, API `--ref`/worktree, fault proxy, Web, `keygen.sh` | [docs/backend-setup.md](docs/backend-setup.md) |
| manage seed data, Flyway branches, or prod tag ritual | [docs/data-strategy.md](docs/data-strategy.md) |
| use Maestro CLI/MCP, Flutter Web `<input>`/`Semantics`, or debug flows | [docs/maestro-guide.md](docs/maestro-guide.md) |
| optimize suite performance or intra-flow navigation | [docs/performance-plan.md](docs/performance-plan.md) |
| run feature-branch stack (`stack-up.sh`), watchdog, process management, or WhatsApp via Fake WAHA (`--waha mock`) / real WAHA | [docs/stack-waha.md](docs/stack-waha.md) |
| commit | [workshop-coord/templates/commits.md](../workshop-coord/templates/commits.md) |
