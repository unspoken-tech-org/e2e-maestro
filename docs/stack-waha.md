# Stack-up, stack-down, stack-procs e WAHA (Fake e real)

## Stack a partir de uma ref da API (`stack-up.sh`)

`stack-up.sh` cria uma worktree git isolada da API em `.runs/worktrees/api` (detached HEAD), sobe Postgres + S3 + API + proxy (e WAHA opcional) e grava o estado em `.runs/stack.env`. O checkout principal (`API_DIR`) não é alterado — nem branch, nem arquivos não commitados. A ref aceita branch, tag ou commit; sem flags, o default é `origin/main` (com `git fetch origin` antes).

```bash
bash workshop-e2e-stack/scripts/stack-up.sh
bash workshop-e2e-stack/scripts/stack-up.sh --branch feat/minha-feature
bash workshop-e2e-stack/scripts/stack-up.sh --api-branch origin/main --no-fetch
bash workshop-e2e-stack/scripts/stack-up.sh --branch feat/minha-feature --waha mock
bash workshop-e2e-stack/scripts/stack-up.sh --branch feat/minha-feature --waha real \
  --whatsapp-redirect-to 11987654321
bash workshop-e2e-stack/scripts/stack-up.sh --branch feat/minha-feature --extra-origin http://localhost:5173
bash workshop-e2e-stack/scripts/stack-up.sh --dry-run --waha real --whatsapp-redirect-to 11987654321
```

Flags: `--branch`/`--api-branch`, `--waha none|mock|real`, `--whatsapp-redirect-to`, `--whatsapp-allowlist`, `--waha-status WORKING`, `--extra-origin`, `--dry-run`, `--no-fetch`. O script falha cedo se já existir `.runs/stack.env` ou se as portas da stack estiverem ocupadas e faz rollback do que já subiu em caso de erro.

Depois de subir:

```bash
bash workshop-e2e-stack/scripts/db-seed.sh --reset
bash workshop-e2e-stack/scripts/doctor.sh
cd ../flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux customers_base
```

## Teardown e processos (`stack-down.sh` / `stack-procs.sh`)

```bash
bash workshop-e2e-stack/scripts/stack-down.sh   # proxy, API, WAHA, DB/S3 e worktree temporária
bash workshop-e2e-stack/scripts/stack-procs.sh list
bash workshop-e2e-stack/scripts/stack-procs.sh kill --all
bash workshop-e2e-stack/scripts/stack-procs.sh kill api proxy
bash workshop-e2e-stack/scripts/stack-procs.sh kill waha
bash workshop-e2e-stack/scripts/stack-procs.sh kill 12345
```

`stack-down.sh` é seguro sem stack ativa: para cada componente se ativo, limpa órfãos por PID file/porta/assinatura e remove `.runs/stack.env` e a worktree temporária sob `.runs/worktrees`.

---

## Fake WAHA (`waha-mock.py`)

`waha-mock.py` é um WAHA falso em Python stdlib (sem Docker e sem rede externa) que responde o contrato consumido pela API (`WahaSessionClient` e `WahaWhatsAppNotificationProvider`): sessões, QR Code e `sendText` com `X-Api-Key`. Porta default `3010` (`E2E_WAHA_PORT`), sessão default `default` (`E2E_WAHA_SESSION`) e chave sintética `E2E_WAHA_API_KEY`.

```bash
# Junto com a stack (API com WHATSAPP_PROVIDER=waha)
bash workshop-e2e-stack/scripts/stack-up.sh --waha mock --waha-status WORKING

# Isolado / ligado pela API por demanda (waha-group.sh)
bash workshop-e2e-stack/scripts/waha-mock-start.sh
E2E_RUNS_DIR=.runs/w2 E2E_WAHA_PORT=3012 bash workshop-e2e-stack/scripts/waha-mock-start.sh
bash workshop-e2e-stack/scripts/waha-mock-stop.sh
```

`waha-group.sh up` sobe o Fake WAHA se necessário, aplica a sessão `WORKING` e religa a API no mesmo código (`api.source`) com `WHATSAPP_NOTIFICATIONS_ENABLED=true`, `WHATSAPP_PROVIDER=waha`, `WAHA_BASE_URL`, `WAHA_SESSION` e `WAHA_API_KEY`. `waha-group.sh down` desfaz tudo (religando a API sem WAHA quando aplicável). O grupo `commercial_whatsapp` do Patrol usa esse fluxo; `E2E_WAHA_SKIP_TEARDOWN_REBOOT=1` pula o reboot de restauração quando a stack será derrubada em seguida.

Estado por execução em `$E2E_RUNS_DIR`: `waha.pid`, `waha.env`, `waha-mock.log`, `waha-messages.jsonl` e `waha-group.state`.

Controle do mock (aceita `POST /_mock/state` com `status`, `exists`, `errorCode`, `sendErrorCode`, `sendStatus`, `startStatus`, `logoutErrorCode`, `latencyMs`, `qrSeed`, `phone`, `pushName`; `POST /_mock/reset`; `GET /_mock/messages`; `GET /_mock/health`):

```bash
KEY="${E2E_WAHA_API_KEY:-workshop-e2e-stack-waha-key-synthetic}"
curl -sS http://127.0.0.1:3010/_mock/health
curl -sS -X POST -H 'Content-Type: application/json' \
  -d '{"status":"WORKING"}' http://127.0.0.1:3010/_mock/state
curl -sS -H "X-Api-Key: $KEY" http://127.0.0.1:3010/_mock/messages
```

Testes: `python3 workshop-e2e-stack/scripts/tests/test_waha_mock.py -v`, `bash workshop-e2e-stack/scripts/tests/test-waha-stack.sh` e `bash workshop-e2e-stack/scripts/tests/test-waha-teardown.sh`.

---

## WAHA real em Docker (`--waha real`)

Para validação manual do WhatsApp com um número real, use o container WAHA isolado em `127.0.0.1:${E2E_WAHA_PORT:-3010}` (mesma imagem/digest de `workshop_rest_api`, engine NOWEB, chave sintética). Como o número conectado é real, use sempre uma trava de dev (`--whatsapp-redirect-to <numero>` ou `--whatsapp-allowlist <csv>`); sem trava, `stack-up.sh` e `api-start.sh` exibem alerta.

```bash
bash workshop-e2e-stack/scripts/stack-up.sh --branch origin/feature/minha-feature --waha real \
  --whatsapp-redirect-to 11987654321
bash workshop-e2e-stack/scripts/waha-real-start.sh
E2E_RUNS_DIR=.runs/w2 E2E_WAHA_PORT=3012 bash workshop-e2e-stack/scripts/waha-real-start.sh
bash workshop-e2e-stack/scripts/waha-real-stop.sh          # preserva o volume de pareamento
bash workshop-e2e-stack/scripts/waha-real-stop.sh --wipe   # apaga o volume de sessões
```

Configuração: `E2E_WAHA_CONTAINER` (`workshop-e2e-stack-waha`), `E2E_WAHA_IMAGE`, `E2E_WAHA_VOLUME` (default `<container>-sessions`), `E2E_WAHA_PORT` (`3010`), `E2E_WAHA_SESSION` (`default`), `E2E_WAHA_API_KEY`, `E2E_WAHA_TIMEOUT_SEC`. Estado em `$E2E_RUNS_DIR/waha-real.env`. Teste offline com docker de mentira: `bash workshop-e2e-stack/scripts/tests/test-waha-real-stack.sh`.
