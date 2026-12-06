# Stack por branch, watchdog e WhatsApp (Fake WAHA / WAHA real)

Movido do `AGENTS.md` (seções 6–8 da `feature/operacao-comercial-os`) na sincronização com a `main`.

## Stack a partir de branches de feature (`stack-up.sh`)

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

# Também sobe os workers w2..wN (mesma tabela de portas/logs de [suite-paralela.md](suite-paralela.md))
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --jobs 2

# Sobe também o Fake WAHA local e liga o WhatsApp automático na API (ver "WhatsApp local com Fake WAHA")
bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature --waha mock

# Sobe o WAHA real em Docker para o smoke manual, com trava de dev (ver "WAHA real local em Docker").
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
- Com `--jobs N`, as worktrees de API/front são compartilhadas por todos os workers (mesmo comportamento de [suite-paralela.md](suite-paralela.md)); cada worker mantém database, portas e `E2E_RUNS_DIR` próprios. O WAHA (mock ou real) é único para a stack (como o Postgres) e é compartilhado pelos workers.

---

## WhatsApp local com Fake WAHA (`--waha mock`)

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

## WAHA real local em Docker (`--waha real`)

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
