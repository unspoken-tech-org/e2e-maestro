# Quickstart — Stack E2E + Patrol

Esta stack fornece banco, S3 de fotos, API e proxy para os testes do Patrol em `flutter-workshop-front`. Os testes em si ficam em `flutter-workshop-front/patrol_test/` e são executados por `flutter-workshop-front/scripts/patrol/run.sh`.

---

## 1. Preparação

Clone `workshop_rest_api` e `flutter-workshop-front` ao lado de `e2e-maestro`:

```text
workshop-fe-be/
├── workshop_rest_api/
├── flutter-workshop-front/
└── e2e-maestro/
```

Crie o `.env` local (opcional; os defaults sintéticos estão em `.env.example`):

```bash
cp -n e2e-maestro/.env.example e2e-maestro/.env
```

---

## 2. Subir a stack

```bash
# 1. Postgres tmpfs + gateway S3 + bucket das fotos
bash e2e-maestro/scripts/db-up.sh

# 2. API Spring Boot (Flyway aplica migrations). Use --ref para branch/tag/commit
bash e2e-maestro/scripts/api-start.sh
# bash e2e-maestro/scripts/api-start.sh --ref origin/feature/minha-branch

# 3. Dados base + (opcional) cenário
bash e2e-maestro/scripts/db-seed.sh --reset
# bash e2e-maestro/scripts/db-seed.sh --reset scenarios/pagination_customers.sql

# 4. Proxy de falhas (entre Flutter Web e API)
bash e2e-maestro/scripts/proxy-start.sh

# 5. Diagnóstico read-only
bash e2e-maestro/scripts/doctor.sh
# bash e2e-maestro/scripts/doctor.sh --context-only
# bash e2e-maestro/scripts/doctor.sh --backend-only
```

Ou, em um comando, use `stack-up.sh` (cria worktree isolada da ref da API, sobe DB+S3+API+proxy e grava `.runs/stack.env`):

```bash
bash e2e-maestro/scripts/stack-up.sh --branch origin/feature/minha-branch --waha mock
# bash e2e-maestro/scripts/stack-up.sh --dry-run --waha real --whatsapp-redirect-to 11987654321
```

---

## 3. Rodar o Patrol

O Patrol lê `E2E_DIR` para localizar esta stack e usa `scripts/patrol/run.sh <linux|web|all> [grupos...]`:

```bash
(cd flutter-workshop-front && E2E_DIR=../e2e-maestro bash scripts/patrol/run.sh linux customers_base commercial_whatsapp)
# (cd flutter-workshop-front && E2E_DIR=../e2e-maestro bash scripts/patrol/run.sh web customers_base)
```

Cada grupo reseta/seeda o banco via `db-seed.sh` + `db/scenarios/<cenario>.sh`, aplica `proxy-mode.sh pass` e roda os testes; o grupo `commercial_whatsapp` sobe o Fake WAHA com `waha-group.sh up` e desliga com `waha-group.sh down`.

---

## 4. Inspeção e teardown

```bash
# Tráfego HTTP do proxy e logs da API
bash e2e-maestro/scripts/trace.sh --errors
bash e2e-maestro/scripts/api-log.sh --errors

# Processos/containers da stack
bash e2e-maestro/scripts/stack-procs.sh list

# Teardown completo (proxy, API, WAHA, DB/S3 e worktree temporária)
bash e2e-maestro/scripts/stack-down.sh
```

Se subiu os componentes manualmente e quer apenas parar processos específicos:

```bash
bash e2e-maestro/scripts/proxy-stop.sh
bash e2e-maestro/scripts/api-stop.sh
bash e2e-maestro/scripts/waha-mock-stop.sh
bash e2e-maestro/scripts/waha-real-stop.sh
bash e2e-maestro/scripts/db-down.sh   # só se nenhuma outra stack usa o container
```
