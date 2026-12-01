# AGENTS.md — Guia de Entrada para Testes E2E (`e2e-maestro`)

Este diretório é a suíte E2E desacoplada do ecossistema `workshop-fe-be`, usando **Maestro + Flutter Web** contra o **backend real (`workshop_rest_api`)** rodando diretamente no terminal (sem imagem Docker da API) e um **PostgreSQL isolado em `tmpfs`**.

> Leia este arquivo primeiro. Para detalhes aprofundados, consulte:
> - [docs/backend-setup.md](docs/backend-setup.md) — banco, API (`--ref` / worktree / pasta), proxy de falhas, Flutter Web e `keygen.sh`
> - [docs/data-strategy.md](docs/data-strategy.md) — planejamento de massa (caminho feliz, triste, edge cases), Flyway em branches com migrations e ritual de atualização da tag de produção
> - [docs/maestro-guide.md](docs/maestro-guide.md) — Maestro CLI, `maestro mcp`, particularidades de Flutter Web (`Semantics` e `<input>`), depuração

---

## 1. Arquitetura e Portas Isoladas

```text
+-------------------+      +-------------------+      +----------------------+      +----------------------+
|  Maestro (Web)    | ---> | Flutter Web (DDC) | ---> | Proxy E2E (proxy.py) | ---> | workshop_rest_api    |
|  CLI / MCP        |      | localhost:3000    |      | 127.0.0.1:8086       |      | 127.0.0.1:8085       |
+-------------------+      +-------------------+      +----------------------+      +----------+-----------+
                                                                                               |
                                                                                               v
                                                                                    +----------------------+
                                                                                    | Postgres 16.16 tmpfs |
                                                                                    | 127.0.0.1:5545       |
                                                                                    +----------------------+
```

- Nenhuma porta colide com o dev local (`5445`, `8080`).
- Todas as configurações e chaves sintéticas vivem em `.env` (copiado de `.env.example`, nunca commitado).

---

## 2. Quickstart (Subir, Semear, Testar, Derrubar)

Execute sempre a partir da raiz do workspace (`workshop-fe-be`):

```bash
# 0. Primeira vez: garanta .env criado a partir de .env.example
cp -n e2e-maestro/.env.example e2e-maestro/.env

# 1. Subir PostgreSQL isolado (porta 5545, tmpfs)
bash e2e-maestro/scripts/db-up.sh

# 2. Subir API (escolha UMA opção):
bash e2e-maestro/scripts/api-start.sh                   # usa API_DIR do .env
bash e2e-maestro/scripts/api-start.sh --ref v1.28.0     # worktree temporário numa tag/branch/commit
bash e2e-maestro/scripts/api-start.sh /caminho/worktree # aponta para outro diretório local

# 3. Semear massa base (compatível com db/metadata.env = tag de produção atual)
bash e2e-maestro/scripts/db-seed.sh --reset
# Opcional: aplicar também um delta de cenário
# bash e2e-maestro/scripts/db-seed.sh --reset scenarios/pagination_customers.sql

# 4. Subir proxy leve (porta 8086 -> API 8085) e Flutter Web (http://localhost:3000)
bash e2e-maestro/scripts/proxy-start.sh
bash e2e-maestro/scripts/web-start.sh
# Para testar tela de setup/auth (401/409):
# bash e2e-maestro/scripts/web-start.sh --no-dev-key

# 5. Rodar flows Maestro (sempre SEQUENCIAL — usa --no-ansi e viewport base 1920x1400)
bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/smoke_customers.yaml
# Override de viewport on-the-fly (WxH ou preset: tall, fhd, desktop, tablet, mobile):
# bash e2e-maestro/scripts/run-flow.sh --viewport mobile e2e-maestro/flows/smoke_customers.yaml
# E2E_VIEWPORT=1440x900 bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/
# Lote numa única invocação do Maestro (amortiza JVM/browser; grava .runs/grupos-<grupo>.tsv):
# bash e2e-maestro/scripts/run-flows.sh base none smoke_customers.yaml happy_device_details.yaml
# Uso: run-flows.sh <grupo> <cenario.sh|none> <flow.yaml...>
# Suíte completa por lotes (base + A..G + cnpj) ou grupos escolhidos:
# bash e2e-maestro/scripts/run-suite.sh            # todos os grupos
# bash e2e-maestro/scripts/run-suite.sh base A F G # grupos específicos
# H0 opt-in (driver Web 100->50 ms por executeJS; ~26% mais rápido na suíte):
# bash e2e-maestro/scripts/maestro-h0.sh
# MAESTRO_BIN=e2e-maestro/.runs/maestro-h0/bin/maestro bash e2e-maestro/scripts/run-flows.sh ...
# Fork opt-in (compila o maestro-client v2.13.0: maestro-web.js injetado uma vez por página e
# sleep de JS configurável por system property; default 50 ms porque o sleep é load-bearing):
# bash e2e-maestro/scripts/maestro-fork.sh
# MAESTRO_BIN=e2e-maestro/.runs/maestro-fork/bin/maestro bash e2e-maestro/scripts/run-flows.sh ...
# Overrides em runtime: MAESTRO_WEB_JS_SLEEP_MS (default 50; 0 é ~30% mais rápido, mas quebra 1 flow)
# e MAESTRO_WEB_JS_INJECT_SLEEP_MS (default 50). No default o fork empata com a H0: o custo real era
# o sleep por leitura, não a reavaliação dos 15.7 KB (o V8 cacheia a compilação do mesmo fonte).
# A H0 continua disponível como fallback.

# Se falhar, faça triagem enxuta em 1 comando (Maestro FAILED + HTTP >=400 + api.log por rid=):
# bash e2e-maestro/scripts/triage.sh

# 6. Teardown completo ao terminar
bash e2e-maestro/scripts/web-stop.sh
bash e2e-maestro/scripts/proxy-stop.sh
bash e2e-maestro/scripts/api-stop.sh
bash e2e-maestro/scripts/db-down.sh
```

---

## 3. Regras Obrigatórias para Agentes

1. **Execução SEQUENCIAL com a chave padrão:** `AuthService.authenticate` incrementa `token_version` mesmo para chaves `ADMIN`. Não rode dois flows em paralelo usando `E2E_ADMIN_API_KEY`. Se precisar de sessões paralelas, gere chaves dedicadas com `scripts/keygen.sh`.
2. **Ordem de subida:** Sempre suba a **API antes** de rodar `db-seed.sh`. O Flyway cria o schema durante o boot da API.
3. **Reset rápido vs recriação:**
   - Entre testes no **mesmo schema**: `bash e2e-maestro/scripts/db-seed.sh --reset` (usa `TRUNCATE ... RESTART IDENTITY CASCADE`, preserva `flyway_schema_history`).
   - Ao trocar de **branch com migrations diferentes** (especialmente downgrade ou conflito de checksum): pare a API e rode `bash e2e-maestro/scripts/db-recreate.sh`.
4. **Reset do proxy:** Se mudar o modo do proxy (`502`, `403html`, `403json`, `refresh400`), sempre volte para `pass` ao fim do teste: `bash e2e-maestro/scripts/proxy-mode.sh pass`.
5. **Segurança e dados:** Nunca use chaves reais de QA/PRD, nunca exponha segredos nos logs e nunca commite `.env` ou `.runs/`.
6. **Flutter Web + `<input>` no Maestro:** `TextFormField` expõe o `aria-label` como `text` no Maestro, **não** o `.value` digitado/carregado. Para validar valores persistidos em telas de detalhe, valide textos fora de `<input>` (cards, títulos, dropdowns, chips, snackbars) ou consulte o banco via `scripts/sql.sh`.
7. **Sem `Semantics(identifier:)`? Não faça gambiarra:** Se um controle interativo do front não tiver `Semantics(identifier: '<page>.<element>')`, adicione-o no código do front seguindo as convenções de `flutter-workshop-front/AGENTS.md` em vez de depender de coordenadas ou rótulos ambíguos.
8. **Quando usar `maestro test` vs `maestro mcp`:**
   - Use **`maestro test --headless`** para rodar flows reproduzíveis e regressões.
   - Use **`maestro mcp --no-viewer`** (`inspect_screen`, `run`, `take_screenshot`) para explorar uma tela nova, descobrir seletores ou investigar uma falha pontual.
9. **Triagem enxuta e economia de contexto (obrigatório ao investigar falhas):**
   - **Sempre rode flows via `bash e2e-maestro/scripts/run-flow.sh <flow>`** (ou passe `--no-ansi` ao `maestro test`); sem `--no-ansi`, os redraws da TUI geram >100 KB (~26k tokens) por flow.
   - **Nunca leia crus** `.runs/proxy-trace.jsonl`, `.runs/maestro-out/.../maestro.log`, `commands.json` ou `.runs/api.log` inteiro. **Nunca leia `.runs/web.log`** para depurar erro de teste (só se `web-start.sh` falhar no boot).
   - **Ordem de triagem:**
     1. `bash e2e-maestro/scripts/triage.sh` (1 chamada: comando `FAILED` do Maestro + erros HTTP com `rid=` + linhas do `api.log` filtradas por `rid=` com stacktrace enxuto).
     2. `bash e2e-maestro/scripts/trace.sh` (`--errors`, `--path`, `--rid`, `--body`, `--headers`; use `--full-body` ou `--all-headers` só se precisar).
     3. `bash e2e-maestro/scripts/api-log.sh --rid <prefixo>` (ou `--errors`; use `--raw` só se precisar do stacktrace de framework).
     4. **Console do app Flutter Web:** só abra `http://localhost:3000` numa sessão separada via browser/CDP quando precisar de `AppLogger`, `FlutterError` ou erros nativos do browser (veja `docs/maestro-guide.md` §4).
10. **Falha durante execução da suíte (continuar até o fim e não corrigir automaticamente):** quando um passo/item de um flow falhar, **não interrompa a bateria nem tente corrigir o erro**. Continue executando os demais flows até concluir toda a execução solicitada e, ao final, faça a triagem enxuta (`triage.sh` / `trace.sh` / `api-log.sh`) e apresente ao usuário o resumo das falhas com a **possível causa** de cada erro, aguardando decisão antes de alterar código ou flows.
