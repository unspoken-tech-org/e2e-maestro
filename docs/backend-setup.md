# Setup de Backend, Banco, Proxy e Flutter Web

Este guia cobre a operação completa da infraestrutura local de E2E em `e2e-maestro/`.

---

## 1. Configuração (`.env`)

Crie `e2e-maestro/.env` a partir de `e2e-maestro/.env.example`:

- `API_DIR`: diretório padrão do repositório `workshop_rest_api`.
- `FRONT_DIR`: diretório padrão do repositório `flutter-workshop-front`.
- Portas isoladas:
  - `E2E_DB_PORT=5545` (Postgres `16.16-alpine3.24` em `tmpfs`)
  - `E2E_API_PORT=8085` (Spring Boot `bootRun`)
  - `E2E_PROXY_PORT=8086` (`scripts/proxy.py`)
  - `E2E_WEB_PORT=3000` (Flutter Web em `http://localhost:3000`: build `--profile` cacheado + servidor estático; `E2E_WEB_MODE=dev` volta ao `flutter run -d web-server`)
- Chaves sintéticas em texto plano (`E2E_ADMIN_API_KEY`, `E2E_SERVICE_BOUND_API_KEY`, `E2E_REVOKED_API_KEY`), cujos hashes SHA-256 estão em `db/sql/00_auth.sql`.

---

## 2. Banco de Dados (`db-*.sh` e `sql.sh`)

O `db-up.sh` sobe dois containers do mesmo compose (`db/compose.e2e.yml`): o Postgres e o
gateway S3-compatível das fotos da OS (Versity S3 Gateway, mesma imagem + digest dos
testes de integração da API), e garante o bucket do worker atual.

| Comando | O que faz | Quando usar |
| :--- | :--- | :--- |
| `bash e2e-maestro/scripts/db-up.sh` | Sobe `e2e-maestro-db` (`tmpfs`, `TZ=America/Sao_Paulo`, `LC_ALL=C.UTF-8`) + `e2e-maestro-s3`, espera o healthcheck e cria o bucket das fotos | Início da sessão |
| `bash e2e-maestro/scripts/db-reset.sh` | `TRUNCATE ... RESTART IDENTITY CASCADE` em todas as tabelas `public` **exceto** `flyway_schema_history` | Entre testes no mesmo schema |
| `bash e2e-maestro/scripts/db-seed.sh [--reset] [cenario.sql ...]` | Valida `flyway_schema_history` vs `db/metadata.env` e aplica `db/sql/00_*.sql .. 99_*.sql` + cenários opcionais | Preparar massa limpa antes de um flow |
| `bash e2e-maestro/scripts/db-recreate.sh` | `docker compose down --volumes` + `up -d --wait` | Troca de branch/tag da API com migrations diferentes |
| `bash e2e-maestro/scripts/db-down.sh` | Derruba o container e libera porta `5545` | Teardown final |
| `bash e2e-maestro/scripts/sql.sh --tables` | Lista tabelas `public` | Inspeção rápida |
| `bash e2e-maestro/scripts/sql.sh --schema <tabela>` | Executa `\d+ <tabela>` | Descobrir colunas/constraints após migration nova |
| `bash e2e-maestro/scripts/sql.sh "SELECT ..."` | Executa query ad-hoc | Validar persistência ou investigar estado |

### Gateway S3 das fotos (`s3-bucket.sh`)

- O container `e2e-maestro-s3` (porta `E2E_S3_PORT`, default `7070`, `tmpfs`) atende todos os workers; o isolamento é por **bucket**, como o banco é por database: `e2e-photos-w<k>` (`E2E_S3_BUCKET`).
- `bash e2e-maestro/scripts/s3-bucket.sh [bucket...]` cria o bucket de forma idempotente (chamado por `db-up.sh`, `workers-up.sh` e `api-start.sh`).
- A API sobe com `APP_PHOTOS_STORAGE_*` apontando para esse endpoint/bucket (`api-start.sh`). O endpoint é loopback em HTTP de propósito: o Chrome trata `http://127.0.0.1` como origem confiável (não é mixed content na página HTTPS do portless) e o Java assina a URL pelo mesmo host.
- `E2E_PHOTOS_STORAGE=0` sobe a API com `app.photos.storage.enabled=false` (operações de foto respondem `502 photo-storage.unavailable`) e dispensa o gateway.

---

## 3. Backend sem Docker (`api-start.sh` / `api-stop.sh`)

A API roda diretamente via `./gradlew :apps:api:bootRun --no-daemon` com perfil `local` apontado para `127.0.0.1:5545` na porta `8085`.

Três formas de escolher a versão da API:

```bash
# 1. Diretório padrão (API_DIR do .env — ideal para testar mudanças locais ainda não commitadas)
bash e2e-maestro/scripts/api-start.sh

# 2. Outro worktree ou clone local
bash e2e-maestro/scripts/api-start.sh /caminho/para/worktree-api

# 3. Qualquer branch, tag ou commit do repositório (cria worktree temporário em .runs/worktrees/)
bash e2e-maestro/scripts/api-start.sh --ref v1.28.0
bash e2e-maestro/scripts/api-start.sh --ref origin/feature/minha-branch
bash e2e-maestro/scripts/api-start.sh --ref a1b2c3d
```

- O script verifica se a porta `8085` já está ocupada antes de iniciar e aguarda `GET http://127.0.0.1:8085/actuator/health` responder `UP`.
- Logs da API ficam em `e2e-maestro/.runs/api.log`.
- `bash e2e-maestro/scripts/api-stop.sh` encerra todo o process group (Gradle + JVM filha), aguarda a porta `8085` liberar e remove automaticamente qualquer worktree temporário criado via `--ref`.

---

## 4. Proxy Leve de Falhas (`proxy-*.sh`)

O front aponta para `http://127.0.0.1:8086` (`scripts/proxy.py`), que encaminha para `http://127.0.0.1:8085` e permite injetar falhas sem alterar código de produção:

```bash
bash e2e-maestro/scripts/proxy-start.sh
bash e2e-maestro/scripts/proxy-mode.sh <modo>
bash e2e-maestro/scripts/proxy-stop.sh
```

| Modo | Comportamento | Cenário testado |
| :--- | :--- | :--- |
| `pass` (padrão) | Encaminha tudo 1:1 para a API (CORS intacto da API) | Fluxos normais |
| `502` | Responde `502 Bad Gateway` com `text/html` em `/v1/*` | Queda de gateway / backend indisponível |
| `403html` | Responde `403 Forbidden` com `text/html` em `/v1/*` (simula WAF/Cloudflare) | Erro 403 genérico (não deve deslogar) |
| `403json` | Responde `403 Forbidden` `application/problem+json` com `code: "auth.access.denied"` em `/v1/*` | Falta de permissão/papel (não deve deslogar) |
| `403revoked` | Responde `403 Forbidden` `application/problem+json` com `code: "auth.invalid.token"` em `/v1/*` | Revogação de credencial (deve forçar logout) |
| `refresh400` | Responde `401` (`auth.token.expired`) em `/v1/*` e `400` em `/api/auth/refresh` | Falha transitória no refresh (não deve deslogar) |

- O log resumido (timestamp, método, path+query sanitizada, status e latência) fica em `e2e-maestro/.runs/proxy.log`.
- O trace completo estilo DevTools Network (headers + request/response bodies sanitizados e truncados em 8 KB, sempre mascarando `Authorization`, `X-API-Key`, tokens e senhas) fica em `e2e-maestro/.runs/proxy-trace.jsonl`.
- Para inspecionar o trace e correlacionar com `api.log` sem poluir o contexto:
  ```bash
  bash e2e-maestro/scripts/triage.sh                                # resumo 1-shot: Maestro FAILED + HTTP >=400 + api.log por rid=
  bash e2e-maestro/scripts/trace.sh                                 # últimas 20 requisições (sem OPTIONS, com rid=X-Request-Id)
  bash e2e-maestro/scripts/trace.sh --errors                        # apenas status >= 400 (bodies truncados em 600 chars)
  bash e2e-maestro/scripts/trace.sh --path /v1/customer --body --headers  # omite headers boilerplate (--all-headers / --full-body se precisar)
  bash e2e-maestro/scripts/api-log.sh --rid 552b192c                # linhas do api.log daquela requisição (stacktraces de framework colapsados)
  bash e2e-maestro/scripts/trace.sh --clear                         # zera o trace antes de um flow
  ```
- Em modos sintéticos, o proxy responde preflight `OPTIONS` e injeta headers CORS incluindo `Idempotency-Key`, evitando falso erro de CORS no browser.

---

## 5. Flutter Web (`web-start.sh` / `web-stop.sh`)

```bash
# Modo padrão (auto-provisiona via DEV_API_KEY = E2E_ADMIN_API_KEY)
bash e2e-maestro/scripts/web-start.sh

# Modo sem DEV_API_KEY (abre na tela de Setup para testar 401/409 e colagem manual de chave)
bash e2e-maestro/scripts/web-start.sh --no-dev-key

# Preservar storage entre reloads (RESET_STORAGE=false, ex.: testar persistência de sessão/offline)
bash e2e-maestro/scripts/web-start.sh --keep-storage

# Apontando para outro worktree do front
bash e2e-maestro/scripts/web-start.sh /caminho/para/worktree-front
```

- Sempre serve em `http://localhost:3000` (Secure Context exigido pelo WebCrypto do `FlutterSecureStorage`).
- **Default `E2E_WEB_MODE=profile`**: um único `flutter build web --profile` por SHA do front, cacheado em `~/.cache/e2e-maestro/web-builds/<chave>/` e servido por worker pelo `scripts/web-server.py`. `--no-dev-key`, `--keep-storage` e o proxy do worker chegam por `window.__E2E_CONFIG__` (injetado no `index.html`, sem rebuildar): o mesmo cache atende todos os workers.
- **`E2E_WEB_MODE=dev`** volta ao `flutter run -d web-server` (um build por worker, `--dart-define` por worker). Estratégia, cache e invalidação em [suite-paralela.md](./suite-paralela.md#flutter-web-build-único-cacheado-por-sha).
- Usa `STORAGE_NAMESPACE=e2e_maestro` e `RESET_STORAGE=true` para não poluir o storage do dev local.
- Logs em `e2e-maestro/.runs/web.log` (build em `web-build.log`).

---

## 6. Geração de Chaves On-Demand (`keygen.sh`)

Para criar uma chave `ADMIN` ou `SERVICE` sintética sob demanda (calculando SHA-256 e fazendo upsert em `api_keys`):

```bash
# Gera chave ADMIN aleatória e imprime o valor em texto plano no stdout
bash e2e-maestro/scripts/keygen.sh --role ADMIN --name e2e-sessao-2

# Insere uma chave específica com bound_device_id (útil para cenários de 409)
bash e2e-maestro/scripts/keygen.sh --role SERVICE --key minha-chave-teste --bound-device outro-pc-01
```
