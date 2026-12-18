# Backend, banco, S3, API e proxy de falhas

Guia de operação dos componentes da stack E2E em `workshop-e2e-stack/`. Configure `.env` a partir de `.env.example` (defaults sintéticos; nunca use chaves reais).

Principais variáveis:

- `API_DIR`: checkout de `workshop_rest_api` (default `../workshop_rest_api`).
- `E2E_DB_HOST`/`E2E_DB_PORT`/`E2E_DB_NAME`/`E2E_DB_USER`/`E2E_DB_PASSWORD`: Postgres E2E (default `127.0.0.1:5545/workshop_db`).
- `E2E_S3_HOST`/`E2E_S3_PORT`/`E2E_S3_*`/`E2E_S3_BUCKET`: gateway S3 das fotos (default `127.0.0.1:7070`, bucket `e2e-photos-w<E2E_WORKER>`).
- `E2E_API_PORT`/`E2E_PROXY_PORT`/`E2E_WEB_PORT`: portas fixas (default `8085`/`8086`/`3000`). Com portless, viram portas efêmeras por sessão e rotas `https://w<k>-<serviço>.<sessão>.localhost`.
- `E2E_USE_PORTLESS=0`: opt-out do portless (portas fixas).
- `E2E_ADMIN_API_KEY` e demais chaves sintéticas: usadas nos testes e nos seeds (`db/sql/00_auth.sql`).
- `E2E_LABEL_SCAN_FIXTURE`: quando definida e não vazia, `api-start.sh` a repassa à API Spring como `APP_LABEL_SCAN_FAKE_FIXTURE`.

---

## 1. Banco de dados (`db-*.sh`)

| Script | O que faz |
| :--- | :--- |
| `bash workshop-e2e-stack/scripts/db-up.sh` | Sobe `workshop-e2e-stack-db` (`tmpfs`, `TZ=America/Sao_Paulo`) + `workshop-e2e-stack-s3` e cria o bucket das fotos |
| `bash workshop-e2e-stack/scripts/db-reset.sh` | `TRUNCATE ... RESTART IDENTITY CASCADE` em todas as tabelas `public` exceto `flyway_schema_history` |
| `bash workshop-e2e-stack/scripts/db-seed.sh [--reset] [--qa] [cenario.sql ...]` | Valida `flyway_schema_history` contra `db/metadata.env` e aplica SQL base + cenários |
| `bash workshop-e2e-stack/scripts/db-recreate.sh` | `db-down.sh` + `db-up.sh` (troca de branch/tag com migrations diferentes) |
| `bash workshop-e2e-stack/scripts/db-down.sh` | Derruba os containers e libera as portas |
| `bash workshop-e2e-stack/scripts/sql.sh --tables` / `--schema <tabela>` / `"SELECT ..."` | Inspeção SQL |
| `bash workshop-e2e-stack/scripts/db-snapshot.sh status` | Diagnóstico do cache de snapshots dos cenários pesados |

O gateway S3 atende a stack em `http://$E2E_S3_HOST:$E2E_S3_PORT`; `s3-bucket.sh [bucket...]` cria buckets de forma idempotente (chamado por `db-up.sh` e `api-start.sh`). `db/scenarios/*.sh` montam a massa de cada grupo e gravam os valores em `$E2E_RUNS_DIR/scenario-*.env`, consumidos pelo Patrol.

---

## 2. API (`api-start.sh` / `api-stop.sh` / `api.sh`)

```bash
# API do API_DIR do .env, em modo jar cacheado por SHA (default)
bash workshop-e2e-stack/scripts/api-start.sh

# Worktree temporária de uma ref (removida no stop)
bash workshop-e2e-stack/scripts/api-start.sh --ref origin/feature/minha-branch

# Diretório local específico
bash workshop-e2e-stack/scripts/api-start.sh /caminho/para/worktree-api
```

- `E2E_API_MODE=jar` (default) compila `:apps:api:bootJar` uma vez por SHA em `~/.cache/workshop-e2e-stack/api-jars/` e sobe com `java -jar`; `E2E_API_MODE=bootrun` usa `./gradlew :apps:api:bootRun`.
- `api-stop.sh` encerra o process group, aguarda a porta liberar e remove a worktree temporária de `--ref`.
- `api-start.sh` grava a origem exata da API em `$E2E_RUNS_DIR/api.source` (usada por `waha-group.sh` para religar no mesmo código) e o marcador `api.whatsapp`.
- `api.sh <METHOD> <path> [body]` usa uma chave ADMIN dedicada de cenário (`$RUNS_DIR/scenario-api-key`) para chamadas ad-hoc; `keygen.sh --role ADMIN --name ...` cria chaves sintéticas extras.
- Logs: `$E2E_RUNS_DIR/api.log`; build: `$E2E_RUNS_DIR/api-build.log`.
- Fixture de leitura de etiqueta (WORKS-169): `E2E_LABEL_SCAN_FIXTURE=<valor> bash workshop-e2e-stack/scripts/api-start.sh` exporta `APP_LABEL_SCAN_FAKE_FIXTURE=$E2E_LABEL_SCAN_FIXTURE` para a API Spring.

---

## 3. Proxy de falhas (`proxy.py`, `proxy-mode.sh`)

O proxy fica entre o cliente e a API (`E2E_PROXY_PORT` → `E2E_API_PORT`), registra trace completo em `$E2E_RUNS_DIR/proxy-trace.jsonl` (segredos mascarados) e permite injetar falhas sem alterar a API:

```bash
bash workshop-e2e-stack/scripts/proxy-start.sh
bash workshop-e2e-stack/scripts/proxy-mode.sh pass
bash workshop-e2e-stack/scripts/proxy-mode.sh 502
bash workshop-e2e-stack/scripts/proxy-mode.sh 403html
bash workshop-e2e-stack/scripts/proxy-mode.sh 403json
bash workshop-e2e-stack/scripts/proxy-mode.sh 403revoked
bash workshop-e2e-stack/scripts/proxy-mode.sh refresh400
bash workshop-e2e-stack/scripts/proxy-stop.sh
```

Sempre volte para `proxy-mode.sh pass` depois de injetar falhas.

O proxy repassa headers de requisição customizados intactos — só remove hop-by-hop e reescreve `Host` — incluindo `X-Workshop-Label-Fixture` (também listado em `ALLOWED_HEADERS` do preflight CORS). Ele não tem injeção dinâmica de headers: `proxy-mode.sh` controla apenas os modos de falha; a fixture de etiqueta vem de `E2E_LABEL_SCAN_FIXTURE` no boot da API ou do header `X-Workshop-Label-Fixture` enviado pelo cliente.

Inspeção de tráfego e logs:

```bash
bash workshop-e2e-stack/scripts/trace.sh                    # últimas 20 requisições
bash workshop-e2e-stack/scripts/trace.sh --errors           # apenas status >= 400
bash workshop-e2e-stack/scripts/trace.sh --rid 552b192c --body
bash workshop-e2e-stack/scripts/trace.sh --clear
bash workshop-e2e-stack/scripts/api-log.sh --errors
bash workshop-e2e-stack/scripts/api-log.sh --rid 552b192c
```

---

## 4. Diagnóstico (`doctor.sh`)

```bash
bash workshop-e2e-stack/scripts/doctor.sh                   # stack completa + contexto
bash workshop-e2e-stack/scripts/doctor.sh --context-only    # só cabeçalho/contexto (read-only)
bash workshop-e2e-stack/scripts/doctor.sh --backend-only    # DB/S3/API, sem proxy
```

O `doctor.sh` é estritamente read-only (não chama `/api/auth/token` nem altera o banco).
