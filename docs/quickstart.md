# Quickstart — subir, semear, testar e derrubar

> Rode sempre a partir da raiz do workspace (`workshop-fe-be`). Guia de entrada: [AGENTS.md](../AGENTS.md).


Execute sempre a partir da raiz do workspace (`workshop-fe-be`):

```bash
# 0. Primeira vez: garanta .env criado a partir de .env.example
cp -n e2e-maestro/.env.example e2e-maestro/.env

# 1. Subir infraestrutura isolada: PostgreSQL (5545) + gateway S3 das fotos (7070), ambos tmpfs,
#    com o bucket e2e-photos-w<k> do worker
bash e2e-maestro/scripts/db-up.sh

# 2. Subir API (escolha UMA opção):
bash e2e-maestro/scripts/api-start.sh                   # usa API_DIR do .env
bash e2e-maestro/scripts/api-start.sh --ref v1.28.0     # worktree temporário numa tag/branch/commit
bash e2e-maestro/scripts/api-start.sh /caminho/worktree # aponta para outro diretório local

# 3. Semear massa base (compatível com db/metadata.env = tag de produção atual)
bash e2e-maestro/scripts/db-seed.sh --reset
# Opcional: aplicar também um delta de cenário
# bash e2e-maestro/scripts/db-seed.sh --reset scenarios/pagination_customers.sql

# 4. Subir proxy leve e Flutter Web (default: portless HTTPS + E2E_WEB_MODE=profile cacheado por SHA;
#    opt-out: E2E_USE_PORTLESS=0 para http://localhost:3000 e E2E_WEB_MODE=dev para flutter run)
bash e2e-maestro/scripts/proxy-start.sh
bash e2e-maestro/scripts/web-start.sh                   # usa FRONT_DIR do .env (ou exportado no shell)
# bash e2e-maestro/scripts/web-start.sh --ref origin/feature/x   # worktree temporário na ref (web-stop remove)
# Para testar tela de setup/auth (401/409):
# bash e2e-maestro/scripts/web-start.sh --no-dev-key

# 4.5. Conferir saúde da stack (read-only; não incrementa token_version nem grava ports.env)
bash e2e-maestro/scripts/doctor.sh
# Só contexto efetivo da stack (sem conectar em DB/API/Web) ou apenas API+DB:
# bash e2e-maestro/scripts/doctor.sh --context-only
# bash e2e-maestro/scripts/doctor.sh --backend-only

# 4.6. Consultar/validar Semantics(identifier:) expostos pelo Flutter:
# bash e2e-maestro/scripts/semantics-index.sh --filter customerDetail
# bash e2e-maestro/scripts/semantics-index.sh --check-flows

# 5. Rodar flows Maestro (sempre SEQUENCIAL — usa --no-ansi e viewport base 1920x1400)
bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/smoke_customers.yaml
# Override de viewport on-the-fly (WxH ou preset: tall, fhd, desktop, tablet, mobile):
# bash e2e-maestro/scripts/run-flow.sh --viewport mobile e2e-maestro/flows/smoke_customers.yaml
# E2E_VIEWPORT=1440x900 bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/
# Lote numa única invocação do Maestro (amortiza JVM/browser; grava .runs/grupos-<grupo>.tsv):
# bash e2e-maestro/scripts/run-flows.sh base none smoke_customers.yaml f24_new_order_from_delivered.yaml
# Uso: run-flows.sh <grupo> <cenario.sh|none> <flow.yaml...>
# Suíte completa por lotes (base + A..G + cnpj + cat + ocom + ocomoff) ou grupos escolhidos:
# bash e2e-maestro/scripts/run-suite.sh            # todos os grupos
# bash e2e-maestro/scripts/run-suite.sh base A F G # grupos específicos
# bash e2e-maestro/scripts/run-suite.sh ocom        # operação comercial da OS (WORKS-17)
# Sanidade rápida (5 flows de alta cobertura, fora da suíte completa):
# bash e2e-maestro/scripts/run-suite.sh smoke
# Suíte em paralelo em 1 comando (sobe w1 se faltar, roda --jobs 4 e derruba só o que subiu; nunca toca em e2e-maestro-db):
# bash e2e-maestro/scripts/run-matrix.sh --jobs 4 --api-dir /caminho/api --front-dir /caminho/front --session minha-sessao
# Ou com w1 já de pé manualmente (ver docs/suite-paralela.md):
# bash e2e-maestro/scripts/run-suite.sh --jobs 4           # sweet spot validado (ocom roda por último em worker efêmero)
# bash e2e-maestro/scripts/run-suite.sh --jobs 3 A D F     # grupos escolhidos, round-robin por peso
# Grupos impactados por diff (sub-PRs):
# bash e2e-maestro/scripts/run-suite.sh $(bash e2e-maestro/scripts/e2e-impactado.sh --range origin/main..HEAD --api ../workshop_rest_api --groups-only)
# maestro-fork v2.2 (DEFAULT): `run-flow.sh` usa `~/.cache/e2e-maestro/maestro-fork/` automaticamente
# (compile/atualize com: bash e2e-maestro/scripts/maestro-fork.sh). É cache compartilhado por hash dos patches
# entre workers e worktrees. Defaults do wrapper (todos sobrescrevíveis por variável de ambiente):
#   MAESTRO_WEB_JS_SLEEP_MS=0          sleep após cada executeJS
#   MAESTRO_WEB_JS_INJECT_SLEEP_MS=50  sleep após injetar maestro-web.js (1x por página)
#   MAESTRO_WEB_INPUT_MODE=bulk        inputText em lote ("char" = loop antigo; MAESTRO_WEB_INPUT_DELAY_MS=0 só no "char")
#   MAESTRO_WEB_ERASE_SELECTALL=true   eraseText via select-all (false = só backspaces)
#   MAESTRO_WEB_POINTER_MOVE_MS=300    movimento do ponteiro no tap (upstream 400; 50ms falha no foco de <input> no Flutter Web mesmo sem animação de rota)
#   MAESTRO_WEB_POINTER_MOVE_MODE=selective  pointer move só nos taps de campo (fixed = delay em todo tap; ver docs/maestro-guide.md §3.7)
#   MAESTRO_WEB_POINTER_MOVE_INPUT_MS=300    delay de foco do modo selective (default = MOVE_MS)
#   MAESTRO_WEB_SETTLE_POLL_MS=50      polling da espera por tela estável (upstream 200)
# Opt-out para o maestro do PATH: E2E_USE_STOCK_MAESTRO=1 bash e2e-maestro/scripts/run-flow.sh <flow>
# Override explícito (vence os dois): MAESTRO_BIN=/caminho/maestro bash e2e-maestro/scripts/run-flow.sh <flow>

# Se falhar, faça triagem enxuta em 1 comando (Maestro FAILED + HTTP >=400 + api.log por rid=):
# bash e2e-maestro/scripts/triage.sh

# 6. Teardown completo ao terminar
bash e2e-maestro/scripts/workers-down.sh   # workers extras (w2/w3), se houver
bash e2e-maestro/scripts/web-stop.sh
bash e2e-maestro/scripts/proxy-stop.sh
bash e2e-maestro/scripts/api-stop.sh
bash e2e-maestro/scripts/db-down.sh
```
