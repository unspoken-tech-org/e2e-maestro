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
- Fake WAHA opcional (`stack-up.sh --waha mock`, §7) em `127.0.0.1:3010` (`E2E_WAHA_PORT`).
- WAHA real opcional em Docker (`stack-up.sh --waha real`, §8) na mesma porta, também restrito a `127.0.0.1`.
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
# Suíte completa por lotes (base + A..G + cnpj + ocom) ou grupos escolhidos:
# bash e2e-maestro/scripts/run-suite.sh            # todos os grupos
# bash e2e-maestro/scripts/run-suite.sh base A F G # grupos específicos
# bash e2e-maestro/scripts/run-suite.sh ocom        # operação comercial da OS (WORKS-17)
# Sanidade rápida (5 flows de alta cobertura, fora da suíte completa):
# bash e2e-maestro/scripts/run-suite.sh smoke
# Suíte em paralelo (2–3 stacks isoladas no mesmo host; ver §5):
# bash e2e-maestro/scripts/run-suite.sh --jobs 2           # w1=(A B cnpj) w2=(F D E C base), G no fim
# bash e2e-maestro/scripts/run-suite.sh --jobs 3 A D F     # grupos escolhidos, round-robin por peso
# H0 opt-in (driver Web 100->50 ms por executeJS; ~26% mais rápido na suíte):
# bash e2e-maestro/scripts/maestro-h0.sh
# MAESTRO_BIN=e2e-maestro/.runs/maestro-h0/bin/maestro bash e2e-maestro/scripts/run-flows.sh ...
# maestro-fork v2.2 (DEFAULT): `run-flow.sh` usa `.runs/maestro-fork/bin/maestro` automaticamente se
# existir (compile/atualize com: bash e2e-maestro/scripts/maestro-fork.sh). É cache compartilhado
# entre workers. Defaults do wrapper (todos sobrescrevíveis por variável de ambiente):
#   MAESTRO_WEB_JS_SLEEP_MS=0          sleep após cada executeJS
#   MAESTRO_WEB_JS_INJECT_SLEEP_MS=50  sleep após injetar maestro-web.js (1x por página)
#   MAESTRO_WEB_INPUT_MODE=bulk        inputText em lote ("char" = loop antigo; MAESTRO_WEB_INPUT_DELAY_MS=0 só no "char")
#   MAESTRO_WEB_ERASE_SELECTALL=true   eraseText via select-all (false = só backspaces)
#   MAESTRO_WEB_POINTER_MOVE_MS=300    movimento do ponteiro no tap (upstream 400; 50ms falha no foco de <input> no Flutter Web mesmo sem animação de rota)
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

Para subir a stack inteira de uma vez a partir de branches/refs (worktrees isolados, sem tocar na branch nem nos arquivos não commitados de `API_DIR`/`FRONT_DIR`), use `stack-up.sh` (§6).

---

## 3. Regras Obrigatórias para Agentes

1. **Execução SEQUENCIAL por stack com a chave padrão:** `AuthService.authenticate` incrementa `token_version` mesmo para chaves `ADMIN`. Não rode dois flows em paralelo **na mesma stack/database** usando `E2E_ADMIN_API_KEY`. Paralelismo só via workers isolados (`run-suite.sh --jobs N`, §5): cada worker tem database própria, então `api_keys`/`token_version` não se cruzam. Para sessões paralelas na mesma stack, gere chaves dedicadas com `scripts/keygen.sh`.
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

---

## 4. Seleção de grupos por impacto

Rode só o necessário: escolha os grupos pela área que mudou (`.runs/` guarda o resultado por grupo).

| Área alterada | Grupos do `run-suite.sh` |
| --- | --- |
| Nova OS / Acessórios / Telefones secundários | `A` |
| Detalhes da OS / Datas / Pagamentos / Contatos / Revisão / Garantia | `B C D` |
| Clientes / Notas / Duplicados / Merge | `base E` |
| CNPJ / Gênero | `cnpj` |
| Listagem de OS / Filtros / Busca / Dashboard | `F` |
| Operação comercial da OS (alertas, ciclo médio, WhatsApp, templates) | `ocom` |
| Proxy / Faults 502 | `G` |
| Checagem rápida de sanidade | `smoke` |

- **`smoke`** (`bash e2e-maestro/scripts/run-suite.sh smoke`): 5 flows rápidos de alta cobertura — `smoke_customers`, `f24_new_order_atomic`, `f24_deliver_confirm_warranty`, `f24_orders_search_ap_os` e `f25_customer_cnpj`. Cada um roda em lote próprio, com o mesmo cenário do seu grupo de origem (`none`, `onda2_lote_a.sh`, `onda2_lote_c.sh`, `onda2_lote_f.sh`, `w2f2_cnpj.sh`).
- **`smoke` não entra no default**: os mesmos flows já estão em `base`/`A`/`C`/`F`/`cnpj`; incluí-lo na suíte completa duplicaria a execução.
- **`G` sem reset de banco no `boot_502`:** o fault `faults/sad_proxy_502_boot.yaml` só força 502 no boot via proxy e não altera dados, então `run_fault` aceita `skip_reset` como 5º argumento e pula `db-seed.sh --reset` nesse caso (os faults seguintes do grupo continuam resetando normalmente).

---

## 5. Suíte em paralelo (workers isolados)

`run-suite.sh --jobs N` (N = 1..3; default 1 = sequencial, comportamento original) roda os grupos em até 3 stacks completas no mesmo host. O Worker 1 é a stack do quickstart; os demais compartilham só o container Postgres (`:5545`), cada um com database própria.

| Worker | `E2E_RUNS_DIR` | `E2E_DB_NAME` | API | Proxy | Web | `E2E_STORAGE_NAMESPACE` |
| --- | --- | --- | --- | --- | --- | --- |
| w1 | `.runs` | `workshop_db` | 8085 | 8086 | 3000 | `e2e_maestro` |
| w2 | `.runs/w2` | `workshop_db_w2` | 8095 | 8096 | 3002 | `e2e_maestro_w2` |
| w3 | `.runs/w3` | `workshop_db_w3` | 8105 | 8106 | 3004 | `e2e_maestro_w3` |

Fórmula para k ≥ 2: API `8085+(k-1)*10`, proxy `8086+(k-1)*10`, web `3000+(k-1)*2`. A tabela vive em um lugar só: `bash e2e-maestro/scripts/workers-up.sh --env <k>` imprime os `export` do worker.

```bash
bash e2e-maestro/scripts/workers-up.sh 2          # checa w1 e sobe w2 (idempotente: reaproveita o que já está saudável)
bash e2e-maestro/scripts/workers-up.sh --check 2  # exit 0 se o w2 está saudável
bash e2e-maestro/scripts/run-suite.sh --jobs 2    # sobe o que faltar, roda, derruba o que subiu
E2E_KEEP_WORKERS=1 bash e2e-maestro/scripts/run-suite.sh --jobs 2   # (ou --keep-workers) mantém os workers no fim
bash e2e-maestro/scripts/workers-down.sh          # derruba todos os w<k> (k>=2) achados em .runs/w*
bash e2e-maestro/scripts/workers-down.sh --only 3 # só o w3
bash e2e-maestro/scripts/workers-down.sh --all    # w<k> + Worker 1 + Postgres (db-down.sh, apaga volume)

# Rodar qualquer script avulso contra um worker: exporte as variáveis dele.
eval "$(bash e2e-maestro/scripts/workers-up.sh --env 2)"; bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/smoke_customers.yaml
```

- **`E2E_RUNS_DIR`**: estado por execução (pids, logs, `proxy-trace.jsonl`, `maestro-out`, `grupos-*.tsv`, `scenario-*.env`). Vindo do ambiente, vence o `.env` (vale também para `E2E_DB_NAME`, portas e `E2E_STORAGE_NAMESPACE`). Triagem de um worker: `E2E_RUNS_DIR=.runs/w2 bash e2e-maestro/scripts/triage.sh`.
- **`db-create-worker.sh <db_name>`**: cria a database extra (idempotente, nunca faz DROP). O schema nasce no boot da API do worker (Flyway), antes do primeiro `db-seed.sh --reset`.
- **Flutter Web**: cada worker roda o próprio `flutter run -d web-server` no mesmo `flutter-workshop-front`. `workers-up.sh` sobe os workers **em série** (o `flutter run` pega o startup lock do SDK e roda `pub get`); depois do boot cada instância compila em `.dart_tool/flutter_build/<hash>` próprio (o hash muda com os `--dart-define`, que diferem por worker). Flows apontam para `localhost:3000`; fora do w1 o `run-flow.sh` roda um espelho em `$E2E_RUNS_DIR/flows-mirror` com a porta trocada.
- **Distribuição**: `G` (faults do proxy) roda sempre por último, isolado, no w1. `--jobs 2` na suíte completa usa a divisão medida w1=`A B cnpj` / w2=`F D E C base`; nos demais casos é round-robin por peso decrescente (`A F D B E cnpj C base`). `smoke` é um grupo único (não é fatiado entre workers).
- **Interrupção no meio de `--jobs N`**: cancelar o processo pai pode deixar subshells `run-suite.sh`/`maestro` rodando em background no `w1`, causando `db-seed --reset` concorrente na execução seguinte. Antes de re-rodar após cancelamento, limpe órfãos com `pkill -f '[r]un-suite.sh'; pkill -f '[m]aestro-fork/bin/maestro'`.
- **Resultado**: log por worker em `.runs/suite-w<k>.log`; cada worker grava `suite-result-<ts>.tsv` (grupo + falhas) no seu `E2E_RUNS_DIR`, e o resumo consolidado soma as falhas de todos (+ `G`), lista os flows não-VERDE lidos dos `grupos-*.tsv` desta execução e grava `.runs/suite-jobs-<ts>.tsv` (`worker grupo flow status duração`). Exit = total de falhas, como no modo sequencial.
- **Cenários que chamam a API** devem usar `http://127.0.0.1:${E2E_API_PORT}` (nunca a porta fixa), senão o worker k bate na API do w1.
- **CORS por worker**: `api-start.sh` exporta `CORS_ALLOWED_ORIGINS` com `http://localhost:${E2E_WEB_PORT}` e `http://127.0.0.1:${E2E_WEB_PORT}` automaticamente.
- **Navegação intra-flow e plano de desempenho**: prefira `flows/subflows/nav_{order,new_order_lookup,customer_detail}.yaml` (sem `launchApp`) em navegações intermediárias, mantendo `boot_home`/`open_*` apenas para provas de persistência pós-reload (§5.1). Histórico completo e medições em [docs/performance-plan.md](docs/performance-plan.md).

---

## 6. Stack a partir de branches de feature (`stack-up.sh`)

`stack-up.sh` cria worktrees git isolados do backend e do front em `.runs/worktrees/{api,front}`, sobe Postgres + API + proxy + Flutter Web e registra o estado em `.runs/stack.env`. Os checkouts principais (`API_DIR`/`FRONT_DIR`) não são alterados — nem a branch, nem arquivos não commitados. As refs aceitam branch, tag ou commit; sem flags, o default é `origin/main` (com `git fetch origin` antes).

```bash
# API e front em origin/main (fetch automático)
bash e2e-maestro/scripts/stack-up.sh

# Mesma ref nos dois repositórios
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature

# Refs independentes
bash e2e-maestro/scripts/stack-up.sh \
  --api-branch feat/WORKS-1-api --front-branch feat/WORKS-2-front

# Sem fetch (usa refs locais já existentes)
bash e2e-maestro/scripts/stack-up.sh --api-branch origin/main --no-fetch

# Também sobe os workers w2..wN (mesma tabela de portas/logs da §5)
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --jobs 2

# Sobe também o Fake WAHA local e liga o WhatsApp automático na API (§7)
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --waha mock

# Sobe o WAHA real em Docker para o smoke manual, com trava de dev (§8).
# O redirect vence a allowlist e manda TODO envio para o número de teste.
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --waha real \
  --whatsapp-redirect-to 5511987654321
# Alternativa: só entrega para os números da allowlist (CSV)
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --waha real \
  --whatsapp-allowlist 5511987654321,5521999998888

# Mock já com a sessão conectada (POST /_mock/state {"status":"WORKING"});
# só E2E_WAHA_START_STATUS não basta: a sessão do mock nasce inexistente/STOPPED
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --waha mock --waha-status WORKING

# Origens extras no CORS da API (repetível; além da porta web e da 3000)
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --extra-origin http://localhost:5173

# Com watchdog: reinicia sozinho o que cair (ver "Watchdog" abaixo)
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --waha mock --watch

# Conferir o parsing/estado das flags sem subir nada
bash e2e-maestro/scripts/stack-up.sh --dry-run --waha real --whatsapp-redirect-to 11987654321

# Depois de subir: semear e rodar
bash e2e-maestro/scripts/db-seed.sh --reset
bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/smoke_customers.yaml

# Ao trocar de refs com migrations diferentes, recrie o banco antes de semear
bash e2e-maestro/scripts/db-recreate.sh
```

O resumo final imprime branches/SHAs, worktrees, URLs/portas de cada worker e os logs (`.runs/api.log`, `.runs/proxy.log`, `.runs/web.log`; workers em `.runs/w<k>/`); com `--waha mock|real`, imprime também a URL do WAHA e o estado da trava de dev (`WHATSAPP_DEV_REDIRECT_TO`/`WHATSAPP_DEV_ALLOWLIST`). Com `--waha real` sem nenhuma trava, o resumo traz um **ALERTA**: o número conectado é real e a API pode notificar clientes.

### Unidade systemd transitória (padrão)

`stack-up.sh` roda dentro de uma unidade systemd de usuário (`systemd-run --user --remain-after-exit --unit stack-<slug>`). Isso é necessário porque `setsid` cria uma sessão nova, mas **não** tira os processos do cgroup da sessão do chamador: quando a sessão do agente termina, API/proxy/web/Fake WAHA/watchdog morrem junto. Com a unidade transitória, eles ficam no cgroup dela e sobrevivem ao fim do chamador; `--remain-after-exit` mantém a unidade ativa depois que o script principal sai.

- **Nome da unidade**: `stack-<slug>`, derivado de `--api-branch`/`--front-branch` (ou `--branch`). Refs iguais geram um slug único; refs diferentes são combinadas. O slug é normalizado para `[a-z0-9-]` e truncado. Ex.: `--branch feature/operacao-comercial-os` → `stack-feature-operacao-comercial-os`.
- **Sobreviver ao fim da última sessão (linger)**: com a unidade ativa, quem mantém a stack viva é o systemd de usuário. Em máquina headless/SSH, habilite o linger uma vez com `loginctl enable-linger "$USER"` e confira com `loginctl show-user "$USER" -p Linger` (`Linger=yes`). Sem linger, ao encerrar a última sessão de login o systemd de usuário termina e leva a unidade junto; o `stack-up.sh` avisa quando encontra `Linger=no`.
- **Sinais**: só **SIGINT** (Ctrl-C) cancela a subida e para a unidade — depois disso, rode `stack-down.sh` para limpar container Postgres/worktrees que tenham ficado. **SIGTERM/SIGHUP** (timeout de ferramenta, fim da sessão ou kill do job) encerram apenas o acompanhamento do journal; a unidade continua subindo e o script imprime como acompanhar (`systemctl --user status stack-<slug>`, `journalctl --user -u stack-<slug> -f`) e como derrubar (`stack-down.sh`).
- **Saída e exit code**: o `stack-up.sh` externo acompanha o journal da unidade (`journalctl --user -u stack-<slug> -f --show-cursor`) e devolve o `ExecMainStatus` do processo principal, então o resumo e o código de saída continuam chegando ao chamador. Ao final do follow, o restante é impresso sem `-f` a partir do último cursor, sem `sleep` fixo.
- **Inspeção/parada manual**: `systemctl --user status stack-<slug>`, `journalctl --user -u stack-<slug> -f` e `systemctl --user stop stack-<slug>`. O caminho normal é `stack-down.sh`, que para e reseta a unidade.
- **Opt-out**: `--no-systemd` ou `STACK_NO_SYSTEMD=1` volta ao caminho antigo (`setsid`), sem unidade. Sem `systemd-run`/gerenciador de usuário acessível, o fallback é automático.
- **Ambiente repassado**: além do `.env` (carregado dentro da unidade), o `stack-up.sh` repassa por prefixo todo `E2E_*`, `WAHA_*`, `WHATSAPP_*`, `FLUTTER_*`, `DART_*` e `PUB_*`, mais uma lista explícita (`SSH_AUTH_SOCK`, `DOCKER_HOST`/`DOCKER_CONTEXT`, `MAVEN_OPTS`/`GRADLE_OPTS`/`GRADLE_USER_HOME`, `JAVA_HOME`/`JAVA_TOOL_OPTIONS`, `PUB_CACHE`, `FLUTTER_ROOT`, `PATH`/`HOME`/`XDG_*`). Os valores vão num arquivo 0600 (`.runs/stack-unit.envfile`) passado via `--property=EnvironmentFile=`, não na linha de comando: segredos como `E2E_ADMIN_API_KEY`/`E2E_DB_PASSWORD` não aparecem em `ps` nem em `systemctl --user show -p Environment`. O `stack-down.sh` apaga o arquivo.
- **Estado**: o nome vai para `.runs/stack.env` (`STACK_SYSTEMD_UNIT`) e também para `.runs/stack-unit.env`, gravado antes do `systemd-run`; assim `stack-down.sh`/`stack-procs.sh` encontram a unidade mesmo se a subida falhar antes de escrever `stack.env`.
- **Reexecução**: se já existe `.runs/stack.env`, o `stack-up.sh` mantém a recusa amigável ("já existe uma stack registrada") e não cria unidade duplicada. Antes de parar/resetar uma unidade de mesmo nome, checa `systemctl --user is-active`: `active`/`activating`/`reloading` recusam a segunda subida (mesmo antes de `write_state`, quando ainda não há `stack.env`); só `failed`/`inactive` são paradas e resetadas. Se o marcador aponta uma unidade anterior com slug diferente ainda ativa, também recusa sem sobrescrever o marcador.
- **Religar componente à mão**: um componente reiniciado fora da unidade (ex.: `api-start.sh` na sessão do agente) cai no cgroup do chamador e morre com ele, mesmo que a stack tenha sido criada sob systemd. Para religar mantendo a proteção, use o watchdog (`--watch`/`stack-watch.sh`, que roda dentro da unidade) ou refaça a stack com `stack-down.sh` + `stack-up.sh`.
- **Falha no meio**: a unidade fica `failed` (o systemd encerra o cgroup restante) e o exit code chega ao chamador; `stack-down.sh` roda `systemctl --user stop` + `reset-failed` e remove o marcador.

### Watchdog (`--watch` / `stack-watch.sh`)

Com `--watch`, ao final do `stack-up.sh` sobe `stack-watch.sh` como processo independente (`setsid`, pid em `.runs/stack-watch.pid`, log em `.runs/stack-watch.log`). A cada `E2E_WATCH_INTERVAL_SEC` (default 15s) ele confere o **Worker 1** e reinicia só o que caiu, com as worktrees/flags de `.runs/stack.env`:

- Postgres (container `e2e-maestro-db`) ausente: recria (tmpfs), reinicia a API (Flyway) e roda `db-seed.sh --reset` — a massa de cenário aplicada antes se perde.
- Fake WAHA (`--waha mock`) morto/sem health: reinicia e reaplica `--waha-status`.
- API/web: pid morto, ou health/HTTP falhando 2 ciclos seguidos. Proxy: pid morto ou porta fechada (volta em modo `pass`, trace zerado).
- Não vigia workers w2..wN nem o WAHA real; sai sozinho se `.runs/stack.env` sumir.

```bash
bash e2e-maestro/scripts/stack-watch.sh status   # start | stop | run (primeiro plano)
```

`stack-down.sh` para o watchdog **antes** de qualquer serviço, para ele não ressuscitar processos.

### Detectar flows impactados (`e2e-impactado.sh`)

Lista os identifiers de `Semantics` removidos/renomeados num diff do front e os flows que ainda os usam (saída `1` se houver), para a seção "E2E impactado" do PR. Heurístico: rotas, textos e endpoints continuam exigindo grep manual em `flows/`.

```bash
bash e2e-maestro/scripts/e2e-impactado.sh origin/feature/<module>..HEAD ../flutter-workshop-front
```

### Inspeção e kill de processos (`stack-procs.sh`)

```bash
# Tabela com componente, worker, PID/container, porta e status.
# Usa PID files + portas canônicas + assinatura de comando/cwd (pega órfãos).
bash e2e-maestro/scripts/stack-procs.sh list

# Encerra tudo (SIGTERM; após 10s, SIGKILL), inclusive o container Postgres
bash e2e-maestro/scripts/stack-procs.sh kill --all

# Por componente (em todos os workers), por worker ou combinação
bash e2e-maestro/scripts/stack-procs.sh kill api web
bash e2e-maestro/scripts/stack-procs.sh kill waha
bash e2e-maestro/scripts/stack-procs.sh kill w2
bash e2e-maestro/scripts/stack-procs.sh kill w2:api

# PID numérico encerra apenas aquele processo (não o grupo)
bash e2e-maestro/scripts/stack-procs.sh kill 12345
```

### Teardown (`stack-down.sh`)

```bash
bash e2e-maestro/scripts/stack-down.sh
```

Para o watchdog (`stack-watch.sh stop`), para e reseta a unidade systemd (`systemctl --user stop` + `reset-failed`, quando registrada), derruba `workers-down.sh --all` (workers + Worker 1 + Postgres), encerra o Fake WAHA (`waha-mock-stop.sh`) e o container WAHA real (`waha-real-stop.sh`), roda `stack-procs.sh kill --all` para limpar órfãos por porta/assinatura, remove as worktrees `.runs/worktrees/{api,front}` com `git worktree remove --force` + `git worktree prune` e apaga `.runs/stack.env`, `.runs/stack-unit.env` e `.runs/stack-unit.envfile`.

- **Estado** (`.runs/stack.env`): `API_BASE_DIR`/`FRONT_BASE_DIR` (checkouts principais), `API_DIR`/`FRONT_DIR` (worktrees ativos), `API_BRANCH`/`API_SHA`, `FRONT_BRANCH`/`FRONT_SHA`, `API_WORKTREE`/`FRONT_WORKTREE`, `STACK_JOBS`, `STACK_SYSTEMD_UNIT` (vazio no fallback `setsid`), `WAHA_MODE` (`none|mock|real`), `WAHA_START_STATUS`, `E2E_CORS_EXTRA_ORIGINS` e as travas `WHATSAPP_DEV_REDIRECT_TO`/`WHATSAPP_DEV_ALLOWLIST`; com mock, `WAHA_PORT`/`WAHA_BASE_URL`/`WAHA_SESSION`; com real, também `WAHA_CONTAINER`/`WAHA_IMAGE`/`WAHA_VOLUME`/`WAHA_PORT`/`WAHA_BASE_URL`/`WAHA_SESSION`.
- `stack-up.sh` **recusa** subir se já existe `.runs/stack.env`; rode `stack-down.sh` antes de trocar de refs. Ele também falha cedo se as portas da stack (incluindo `E2E_WAHA_PORT` com `--waha mock|real`) já estiverem ocupadas — com `--waha real`, um container `e2e-maestro-waha` já saudável é reaproveitado.
- Com `--jobs N`, as worktrees de API/front são compartilhadas por todos os workers (mesmo comportamento da §5); cada worker mantém database, portas e `E2E_RUNS_DIR` próprios. O WAHA (mock ou real) é único para a stack (como o Postgres) e é compartilhado pelos workers.

---

## 7. WhatsApp local com Fake WAHA (`--waha mock`)

`scripts/waha-mock.py` é um WAHA falso em Python stdlib (sem Docker e sem rede externa) que responde o contrato consumido pelo `workshop_rest_api` (`WahaSessionClient` e `WahaWhatsAppNotificationProvider`): sessões, QR Code e `sendText` com `X-Api-Key`. Porta default `3010` (`E2E_WAHA_PORT`), sessão default `default` (`E2E_WAHA_SESSION`) e chave sintética `E2E_WAHA_API_KEY` (nunca use chave real).

```bash
# Stack completa com WhatsApp automático ligado no Fake WAHA
bash e2e-maestro/scripts/stack-up.sh --waha mock

# Só o mock (fora do stack-up), em qualquer E2E_RUNS_DIR/porta
bash e2e-maestro/scripts/waha-mock-start.sh
E2E_RUNS_DIR=.runs/w2 E2E_WAHA_PORT=3012 bash e2e-maestro/scripts/waha-mock-start.sh
bash e2e-maestro/scripts/waha-mock-stop.sh
```

Com `--waha mock`, a API sobe com `WHATSAPP_NOTIFICATIONS_ENABLED=true`, `WHATSAPP_PROVIDER=waha`, `WAHA_BASE_URL=http://127.0.0.1:$E2E_WAHA_PORT` e `WAHA_SESSION`/`WAHA_API_KEY` do `.env`/ambiente; `stack-procs.sh list|kill` passa a enxergar o componente `waha` e `stack-down.sh` encerra o mock. Sem a flag (`--waha none`, default), o WhatsApp automático continua desligado (`noop`).

### Ciclo de sessão (contrato real)

O mock começa **sem sessão criada**: `GET /api/sessions/{session}` responde 404, que o backend traduz para `STOPPED`. O fluxo de conectar/desconectar é exercitado de ponta a ponta, inclusive o fallback de criação de sessão do `WahaSessionClient`:

```bash
BASE=http://127.0.0.1:3010
KEY="${E2E_WAHA_API_KEY:-e2e-maestro-waha-key-synthetic}"

curl -s -H "X-Api-Key: $KEY" "$BASE/api/sessions/default"                  # 404 -> STOPPED na API
curl -s -H "X-Api-Key: $KEY" -X POST "$BASE/api/sessions/default/start"    # 404 -> cliente cria
curl -s -H "X-Api-Key: $KEY" -H 'Content-Type: application/json' \
  -d '{"name":"default","start":true}' "$BASE/api/sessions"                # 201 SCAN_QR_CODE
curl -s -H "X-Api-Key: $KEY" -H 'Accept: application/json' "$BASE/api/default/auth/qr"
curl -s -H "X-Api-Key: $KEY" -X POST "$BASE/api/sessions/default/logout"   # STOPPED
```

Estados: `STOPPED`, `STARTING`, `SCAN_QR_CODE`, `WORKING`, `FAILED`. Em `WORKING` o `GET` inclui `me: {"id":"<telefone>@c.us","pushName":...}` — é daí que o backend deriva o telefone conectado. `POST /api/sessions/{session}/start` transita para `SCAN_QR_CODE` (ou `E2E_WAHA_START_STATUS`), `logout`/`stop` voltam para `STOPPED` e `POST /api/sendText` valida `X-Api-Key`, registra o payload e devolve `201` com `id` sintético.

### Controle do mock (fora de `/api`, sem `X-Api-Key`)

```bash
# Forçar estado, erros e latência
curl -s -X POST "$BASE/_mock/state" -H 'Content-Type: application/json' -d '{"status":"WORKING"}'
curl -s -X POST "$BASE/_mock/state" -H 'Content-Type: application/json' -d '{"errorCode":500}'
curl -s -X POST "$BASE/_mock/state" -H 'Content-Type: application/json' \
  -d '{"sendErrorCode":500,"latencyMs":300}'
# Número sem WhatsApp: GET /api/contacts/check-exists passa a responder numberExists=false
curl -s -X POST "$BASE/_mock/state" -H 'Content-Type: application/json' -d '{"numberExists":false}'

# Mensagens registradas por sendText (session, chatId, text, timestamp)
curl -s "$BASE/_mock/messages"

# Volta ao padrão (sessão não criada, STOPPED, sem erros) e limpa mensagens
curl -s -X POST "$BASE/_mock/reset"

curl -s "$BASE/_mock/health"   # 200 ok
```

Campos aceitos em `POST /_mock/state`: `status`, `exists`, `errorCode`, `sendErrorCode`, `sendStatus`, `startStatus`, `startErrorCode`, `logoutErrorCode`, `latencyMs`, `qrSeed`, `phone`, `pushName` (campo desconhecido ou valor inválido → 400). `errorCode` vale para qualquer rota `/api/*`; `sendErrorCode`/`sendStatus` só para `POST /api/sendText`. `status` implica `exists=true`; `POST /_mock/reset` também trunca `waha-messages.jsonl`.

### Arquivos e validação

- Estado por execução em `$E2E_RUNS_DIR`: `waha.pid`, `waha.env`, `waha-mock.log` e `waha-messages.jsonl` (JSONL opcional; a lista em memória é servida por `/_mock/messages`).
- `stack-procs.sh list` mostra `waha` por PID file, porta e assinatura de comando (pega órfãos); `stack-procs.sh kill waha` encerra o mock e libera a porta.
- Testes: `python3 e2e-maestro/scripts/tests/test_waha_mock.py -v` (contrato de todas as rotas/estados) e `bash e2e-maestro/scripts/tests/test-waha-stack.sh` (start/stop idempotentes + detecção/kill pelo `stack-procs.sh`, em cópia temporária e porta livre).

---

## 8. WAHA real local em Docker (`--waha real`)

Para validar o WhatsApp **de ponta a ponta** (QR Code real, sessão pareada e envio de verdade), suba o WAHA real em um container Docker isolado. Ele usa a mesma imagem + engine do `workshop_rest_api` (`devlikeapro/waha:noweb-2026.11.1`, digest fixo em `E2E_WAHA_IMAGE`), publica **somente** `127.0.0.1:${E2E_WAHA_PORT:-3010}` e autentica com a chave sintética `E2E_WAHA_API_KEY` (nunca use uma chave real).

> **Atenção:** aqui o número conectado é real. Use sempre uma trava de dev. Com `--whatsapp-redirect-to`, todo envio vai para o seu número de teste; com `--whatsapp-allowlist`, só os números listados recebem. Sem nenhuma das duas, `stack-up.sh` e `api-start.sh` imprimem um alerta e a API pode notificar clientes reais.

### Smoke test manual (QR Code no Flutter Web local)

```bash
# 1. Garanta o .env e a massa base
cp -n e2e-maestro/.env.example e2e-maestro/.env
# --branch vale para API e front; sem ele, os dois sobem de origin/main.
# Use a ref que contém a trava de dev (ex.: origin/feature/operacao-comercial-os).
bash e2e-maestro/scripts/stack-up.sh --branch origin/feature/operacao-comercial-os --waha real \
  --whatsapp-redirect-to 5511987654321   # troque pelo SEU número (DDD + 8/9 dígitos ou 55...)
bash e2e-maestro/scripts/db-seed.sh --reset

# 2. Abra o Flutter Web e faça login
#    http://localhost:3000

# 3. Conecte o WhatsApp
#    Configurações > Mensagens > "Conectar WhatsApp" > escaneie o QR Code
#    no celular (WhatsApp > Dispositivos conectados > Conectar dispositivo).
#    O container já sobe a sessão WHATSAPP_START_SESSION; se o QR expirar,
#    clique em "Conectar WhatsApp" de novo.

# 4. Dispare uma notificação (ex.: mudar o status de uma OS com cliente elegível)
#    e confirme que a mensagem chegou no número do redirect, não no cliente.

# 5. Acompanhe o WAHA e a API
docker logs -f e2e-maestro-waha
tail -f e2e-maestro/.runs/api.log

# 6. Teardown (o stack-down para e remove o container; o volume de pareamento fica)
bash e2e-maestro/scripts/stack-down.sh

# Apagar também o pareamento (próxima subida pede QR novo)
bash e2e-maestro/scripts/waha-real-stop.sh --wipe
```

- **Estado da trava no resumo**: `redirect` vence `allowlist` (igual ao backend); o resumo final mostra qual está ativa, o número canônico e o alerta quando não há nenhuma.
- **Variáveis de ambiente**: `WHATSAPP_DEV_REDIRECT_TO` e `WHATSAPP_DEV_ALLOWLIST` também funcionam sem flags; a flag vence o ambiente.
- **Sessão persistente**: o volume default `e2e-maestro-waha-sessions` preserva o pareamento entre `stop`/`start` e `stack-down.sh`. Ele só é apagado com `waha-real-stop.sh --wipe`.
- **Sem QR no dashboard**: o dashboard/Swagger ficam desligados, como em produção. O QR sai pela API (`GET /v1/whatsapp-sessions/qr`, usado pelo Flutter) ou direto do WAHA:

```bash
curl -fsS -H "X-Api-Key: ${E2E_WAHA_API_KEY:-e2e-maestro-waha-key-synthetic}" \
  "http://127.0.0.1:${E2E_WAHA_PORT:-3010}/api/${E2E_WAHA_SESSION:-default}/auth/qr?format=image" \
  -o /tmp/waha-qr.png
```

### Scripts e inspeção

```bash
# Só o container (fora do stack-up), em qualquer E2E_RUNS_DIR/porta
bash e2e-maestro/scripts/waha-real-start.sh
E2E_RUNS_DIR=.runs/w2 E2E_WAHA_PORT=3012 bash e2e-maestro/scripts/waha-real-start.sh
bash e2e-maestro/scripts/waha-real-stop.sh          # preserva o pareamento
bash e2e-maestro/scripts/waha-real-stop.sh --wipe   # apaga o volume de sessões

# stack-procs.sh vê o container como componente waha
bash e2e-maestro/scripts/stack-procs.sh list        # waha - <container> <porta> vivo (container)
bash e2e-maestro/scripts/stack-procs.sh kill waha   # encerra mock e/ou container real
```

- Configuração em `.env`: `E2E_WAHA_CONTAINER` (`e2e-maestro-waha`), `E2E_WAHA_IMAGE`, `E2E_WAHA_VOLUME` (default `<container>-sessions`), `E2E_WAHA_PORT` (`3010`), `E2E_WAHA_SESSION` (`default`), `E2E_WAHA_API_KEY`, `E2E_WAHA_TIMEOUT_SEC` (`120`, healthcheck em `/ping`).
- Estado em `$E2E_RUNS_DIR/waha-real.env`; logs do container em `docker logs -f e2e-maestro-waha`.
- `--waha mock` continua sendo o caminho para flows automatizados (sem celular/QR); `--waha real` é para o smoke manual. Os workers 2..N compartilham o mesmo WAHA da stack.
- Teste da integração (docker de mentira, não baixa imagem): `bash e2e-maestro/scripts/tests/test-waha-real-stack.sh`.
