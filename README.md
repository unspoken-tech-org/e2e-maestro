# Eletroluk Workshop Management System — E2E Test Suite

![Maestro](https://img.shields.io/badge/Maestro-E2E_Automation-6C47FF?style=flat)
![Flutter Web](https://img.shields.io/badge/Flutter-Web_Profile-02569B?style=flat&logo=flutter&logoColor=white)
![Spring Boot](https://img.shields.io/badge/Spring_Boot-Real_API-6DB33F?style=flat&logo=springboot&logoColor=white)
![PostgreSQL 16](https://img.shields.io/badge/PostgreSQL-16_tmpfs-4169E1?style=flat&logo=postgresql&logoColor=white)
![Bash & Python](https://img.shields.io/badge/Harness-Bash_%26_Python-4EAA25?style=flat&logo=gnubash&logoColor=white)

Decoupled end-to-end test suite and local orchestration harness for the **Eletroluk Workshop Management System** — running **70+ Maestro flows** against the real Spring Boot API, Flutter Web client, and an isolated `tmpfs` PostgreSQL database with 100% synthetic data.

> **Part of the Eletroluk Full-Stack System:** validates real end-to-end journeys across the backend API ([`workshop_rest_api`](https://github.com/unspoken-tech-org/workshop_rest_api)) and the Flutter client ([`flutter-workshop-front`](https://github.com/unspoken-tech-org/flutter-workshop-front)), governed by the multi-repo workflow hub in [`workshop-coord`](https://github.com/unspoken-tech-org/workshop-coord).

---

## Engineering Highlights

- **Full-Stack Ephemeral Environment:** Boots the real Spring Boot API, a SHA-cached Flutter Web `profile` bundle served with runtime config injection (`window.__E2E_CONFIG__`), and an isolated PostgreSQL 16 instance backed by `tmpfs` with deterministic SQL seeds (`db/sql/`) and synthetic API keys — zero coupling to QA or production environments.
- **Parallel Workers & Session Isolation:** `run-matrix.sh --jobs N` spins up independent worker stacks (per-worker database, API, proxy, and web server) routed through `portless` HTTPS (`https://w<k>-<service>.<session>.localhost`), using Longest-Processing-Time (LPT) scheduling and DB snapshot caching to keep full-suite runs fast.
- **Programmable Fault-Injection Proxy:** A lightweight Python HTTP proxy ([`scripts/proxy.py`](scripts/proxy.py)) sits between Flutter Web and the API, recording structured JSONL traffic traces and supporting live failure injection (`pass`, `502`, `403html`, `403json`, `refresh400`) to verify error handling, token refresh, and atomic rollbacks.
- **WhatsApp / WAHA Integration Harness:** Includes a local Fake WAHA server ([`scripts/waha-mock.py`](scripts/waha-mock.py)) for deterministic notification testing, plus optional real WAHA container orchestration guarded by mandatory dev-redirect / allowlist safety locks.
- **Impact-Based Selection & Selector Verification:** [`e2e-impactado.sh`](scripts/e2e-impactado.sh) maps Git diffs in the API and Flutter repos to the exact impacted test groups, while [`semantics-index.sh --check-flows`](scripts/semantics-index.sh) cross-checks every Maestro `id:` selector against Flutter's `Semantics(identifier:)` tree to catch broken selectors before running a browser.
- **Self-Tested Harness & One-Command Triage:** [`check-e2e.sh`](scripts/check-e2e.sh) enforces flow linting, orphan-flow detection, ShellCheck, and 14 harness unit test scripts. When a flow fails, [`triage.sh`](scripts/triage.sh) correlates Maestro output, proxy traces, and API logs in a single summary.

---

## Architecture

```text
Maestro Flows (71 flows + 10 subflows + 3 fault flows)
        │
        ▼  Headless Chromium (Semantics id: selectors)
Flutter Web (profile bundle, runtime window.__E2E_CONFIG__)
        │
        ▼  HTTP / HTTPS (portless per-worker isolation)
Fault-Injection Proxy (scripts/proxy.py — pass | 502 | 403html | 403json | refresh400)
        │
        ▼
workshop_rest_api (Spring Boot 3.5 — real Flyway migrations & RS256 auth)
   ├──▶ PostgreSQL 16 (Docker tmpfs + deterministic synthetic seeds)
   └──▶ Fake WAHA (scripts/waha-mock.py) or isolated WAHA container
```

---

## Quickstart

Clone all three sibling repositories into the same workspace directory:

```text
workshop-fe-be/
├── workshop_rest_api/
├── flutter-workshop-front/
└── e2e-maestro/
```

Run commands from the workspace root (`workshop-fe-be/`):

```bash
# 1. Optional: copy .env.example to .env if you want custom paths or ports
cp e2e-maestro/.env.example e2e-maestro/.env

# 2. Boot the isolated stack (tmpfs Postgres + API + proxy + Flutter Web)
bash e2e-maestro/scripts/stack-up.sh --waha mock

# 3. Verify stack readiness (read-only)
bash e2e-maestro/scripts/doctor.sh

# 4. Run the smoke suite (5 high-coverage flows)
bash e2e-maestro/scripts/run-suite.sh smoke

# 5. Or run impacted groups in parallel across 4 isolated workers
bash e2e-maestro/scripts/run-matrix.sh --jobs 4

# 6. Validate flow lint, Semantics coverage, and harness unit tests
bash e2e-maestro/scripts/check-e2e.sh

# 7. Tear down the stack
bash e2e-maestro/scripts/stack-down.sh
```

> **Prerequisites:** Docker, Java 25 (for `workshop_rest_api`), Flutter SDK, Python 3, `psql`, and Maestro CLI (or the patched build via `scripts/maestro-fork.sh`).

---

## Repository Structure

```text
e2e-maestro/
├── db/
│   ├── compose.e2e.yml       # Ephemeral PostgreSQL 16 (tmpfs)
│   ├── sql/                  # Base synthetic seeds (auth, catalog, customers, orders)
│   └── scenarios/            # Scenario seed builders with DB snapshot caching
├── flows/
│   ├── auth/                 # Authentication & device-binding sad paths
│   ├── faults/               # Proxy fault-injection flows (502 / rollback / boot)
│   ├── subflows/             # Reusable navigation & boot subflows
│   └── *.yaml                # Feature & regression flows (orders, devices, billing, WhatsApp)
├── scripts/
│   ├── stack-up.sh           # Full-stack lifecycle orchestration (API, proxy, Web, WAHA)
│   ├── run-matrix.sh         # Multi-worker parallel runner (LPT scheduling)
│   ├── proxy.py              # Fault-injection & JSONL tracing proxy
│   ├── waha-mock.py          # Deterministic Fake WAHA server
│   ├── e2e-impactado.sh      # Git diff -> impacted E2E group mapper
│   ├── semantics-index.sh    # Flutter Semantics(identifier:) indexer & verifier
│   ├── check-e2e.sh          # Flow lint, orphan check, ShellCheck & harness unit tests
│   └── triage.sh             # One-command failure triage (Maestro + proxy + API logs)
├── docs/                     # Detailed operational guides (in Portuguese)
├── .env.example              # Synthetic local defaults (zero real secrets)
└── AGENTS.md                 # Suite guardrails & workflow rules
```

---

## License

Proprietary software developed for internal operational use at Eletroluk. Shared publicly as a production engineering reference.
