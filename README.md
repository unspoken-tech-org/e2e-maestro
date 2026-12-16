# Eletroluk Workshop Management System — Stack E2E

![Spring Boot](https://img.shields.io/badge/Spring_Boot-Real_API-6DB33F?style=flat&logo=springboot&logoColor=white)
![PostgreSQL 16](https://img.shields.io/badge/PostgreSQL-16_tmpfs-4169E1?style=flat&logo=postgresql&logoColor=white)
![Docker Compose](https://img.shields.io/badge/Docker-Compose-2496ED?style=flat&logo=docker&logoColor=white)
![Bash & Python](https://img.shields.io/badge/Harness-Bash_%26_Python-4EAA25?style=flat&logo=gnubash&logoColor=white)

Stack/infraestrutura E2E local para o **Eletroluk Workshop Management System**: banco PostgreSQL 16 em `tmpfs`, gateway S3-compatível para fotos das OS, API Spring Boot real, proxy de injeção de falhas e Fake WAHA (WhatsApp automático).

Os testes E2E e o runner **Patrol** vivem em [`flutter-workshop-front`](https://github.com/unspoken-tech-org/flutter-workshop-front) (`scripts/patrol/`). Este repositório fornece apenas a stack e os utilitários de dados/API usados pelo Patrol e por verificações de backend.

> **Parte do workspace full-stack:** [`workshop_rest_api`](https://github.com/unspoken-tech-org/workshop_rest_api), [`flutter-workshop-front`](https://github.com/unspoken-tech-org/flutter-workshop-front), `workshop-e2e-stack` e [`workshop-coord`](https://github.com/unspoken-tech-org/workshop-coord).

---

## Componentes

- **PostgreSQL 16 temporário:** container `workshop-e2e-stack-db` em `tmpfs` (`127.0.0.1:5545`, database `workshop_db`) com seed SQL sintético em `db/sql/`.
- **Gateway S3 das fotos:** container `workshop-e2e-stack-s3` (`127.0.0.1:7070`) no mesmo compose, com isolamento por bucket (`e2e-photos-w<E2E_WORKER>`).
- **API Spring Boot real:** `api-start.sh` sobe a API de `workshop_rest_api` com cache de bootJar por SHA e worktree temporária via `--ref`.
- **Proxy de falhas:** `scripts/proxy.py` entre Flutter Web e API, registrando trace JSONL e injetando modos `pass`, `502`, `403html`, `403json`, `403revoked` e `refresh400` (`proxy-mode.sh`).
- **Fake WAHA:** `scripts/waha-mock.py` simula sessões, QR Code e `sendText`; `waha-group.sh` liga/desliga a API com WhatsApp automático para o grupo `commercial_whatsapp` do Patrol. WAHA real em Docker é opcional (`--waha real`).
- **Cenários de dados:** `db/scenarios/*.sh` montam a massa de cada grupo e gravam os valores em `$E2E_RUNS_DIR/scenario-*.env`, lidos pelo Patrol.
- **Isolamento por sessão:** com `portless` no `PATH`, cada stack usa portas efêmeras publicadas em `https://w<k>-<serviço>.<sessão>.localhost`; opt-out com `E2E_USE_PORTLESS=0`.

---

## Quickstart

Clone os repositórios irmãos no mesmo diretório:

```text
workshop-fe-be/
├── workshop_rest_api/
├── flutter-workshop-front/
└── workshop-e2e-stack/
```

```bash
# 1. Configuração local (opcional; defaults sintéticos em .env.example)
cp workshop-e2e-stack/.env.example workshop-e2e-stack/.env

# 2. Subir o banco tmpfs + gateway S3
bash workshop-e2e-stack/scripts/db-up.sh

# 3. Subir a API (Flyway aplica as migrations) e semear os dados base
bash workshop-e2e-stack/scripts/api-start.sh
# bash workshop-e2e-stack/scripts/api-start.sh --ref origin/feature/minha-branch
bash workshop-e2e-stack/scripts/db-seed.sh --reset

# 4. Subir o proxy de falhas
bash workshop-e2e-stack/scripts/proxy-start.sh

# 5. Conferir a stack (read-only)
bash workshop-e2e-stack/scripts/doctor.sh

# 6. Rodar o Patrol apontando para esta stack
(cd flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux <grupo>)
# ou: (cd flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux customers_base commercial_whatsapp)

# 7. Derrubar a stack
bash workshop-e2e-stack/scripts/stack-down.sh
```

Alternativamente, `bash workshop-e2e-stack/scripts/stack-up.sh` sobe DB+S3+API+proxy (e WAHA opcional) a partir de uma worktree isolada da ref pedida e grava o estado em `.runs/stack.env`.

> **Pré-requisitos:** Docker, Java 25 (para construir/rodar a API), Python 3, `psql` e, para o Patrol, Flutter/Dart conforme o repositório do frontend.

---

## Estrutura

```text
workshop-e2e-stack/
├── db/
│   ├── compose.e2e.yml       # PostgreSQL 16 tmpfs + gateway S3 de fotos
│   ├── fixtures/fotos/       # Imagens sintéticas usadas pelos cenários
│   ├── sql/                  # Base sintética + deltas opcionais
│   └── scenarios/            # Cenários ativos usados pelo Patrol
├── scripts/
│   ├── db-*.sh               # Start/stop/reset/seed/snapshot do banco
│   ├── s3-bucket.sh          # Criação idempotente dos buckets de fotos
│   ├── api-start.sh          # Boot da API (jar cacheado por SHA / --ref)
│   ├── api-stop.sh / api.sh  # Stop e cliente HTTP autenticado
│   ├── proxy*.sh / proxy.py  # Proxy de falhas e trace
│   ├── waha*.sh / waha-mock.py # Fake WAHA (e WAHA real opcional)
│   ├── stack-up.sh / stack-down.sh / stack-procs.sh
│   ├── doctor.sh             # Diagnóstico read-only da stack
│   ├── sql.sh / keygen.sh / cpfgen.sh / cnpjgen.sh
│   ├── trace.sh / api-log.sh # Inspeção de tráfego e logs da API
│   └── tests/                # Testes unitários do harness
├── docs/                     # Guias operacionais
├── .env.example              # Defaults sintéticos (zero segredos reais)
└── AGENTS.md                 # Guardrails do repositório
```

---

## License

Proprietary software developed for internal operational use at Eletroluk. Shared publicly as a production engineering reference.
