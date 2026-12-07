# Suíte E2E por grupos e em paralelo

## Escolha de grupos por impacto

| Área alterada | Grupos no `run-suite.sh` |
| :--- | :--- |
| Nova OS / Acessórios / Telefones secundários | `A1 A2` (alias `A`) |
| Detalhes da OS / Datas / Pagamentos / Contatos / Revisão / Garantia | `B C D1 D2` (alias `D`) |
| Clientes / Notas / Duplicados / Merge / Tamanho da fonte | `base E` |
| CNPJ / Gênero | `cnpj` |
| Lista de OS / Filtros / Busca / Dashboard | `F` |
| Operações comerciais de OS (alertas, ciclo médio, WhatsApp, templates) | `ocom` |
| Templates/notificações com WhatsApp desconectado (bloqueios) | `ocomoff` |
| Proxy / Falhas 502 | `G` |
| Sanity check rápido (excluído da suíte padrão) | `smoke` |

- **Aliases (retrocompatibilidade da CLI):** `A` = `A1 A2` e `D` = `D1 D2`. Em `--jobs 1` o alias roda o lote inteiro num batch único; em `--jobs N` as metades viram grupos independentes e o escalonador pode mandá-las para workers diferentes.
- **`legib` foi absorvido por `base`** (`f27_tamanho_fonte_configuracoes` usa o mesmo seed `none`): a suíte default tem 65 flows e não repete o flow. `legib` continua aceito avulso; passar `base legib` junto emite aviso e ignora o `legib` (não duplica).

---


`run-suite.sh --jobs N` (N = 1..6; default 1 = sequencial, comportamento original) roda os grupos em até 6 stacks completas no mesmo host. O Worker 1 é a stack do quickstart; os demais compartilham só o container Postgres (`:5545`), cada um com database própria.

| Worker | `E2E_RUNS_DIR` | `E2E_DB_NAME` | API | Proxy | Web | Fake WAHA | `E2E_STORAGE_NAMESPACE` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| w1 | `.runs` | `workshop_db` | 8085 | 8086 | 3000 | 3010 | `e2e_maestro` |
| w2 | `.runs/w2` | `workshop_db_w2` | 8095 | 8096 | 3002 | 3012 | `e2e_maestro_w2` |
| w3 | `.runs/w3` | `workshop_db_w3` | 8105 | 8106 | 3004 | 3014 | `e2e_maestro_w3` |

Fórmula para k ≥ 2: API `8085+(k-1)*10`, proxy `8086+(k-1)*10`, web `3000+(k-1)*2`, Fake WAHA (`E2E_WAHA_PORT`) `3010+(k-1)*2`. A tabela vive em um lugar só: `bash e2e-maestro/scripts/workers-up.sh --env <k>` imprime os `export` do worker. **Essas portas fixas são o modo legado (`E2E_USE_PORTLESS=0`);** no modo portless (default) API/proxy/web/Fake WAHA de cada worker sobem em porta efêmera própria — veja [Isolamento de workers com portless](#isolamento-de-workers-com-portless).

```bash
bash e2e-maestro/scripts/workers-up.sh 2          # checa w1 e sobe w2 (idempotente: reaproveita o que já está saudável)
bash e2e-maestro/scripts/workers-up.sh --check 2  # exit 0 se o w2 está saudável
bash e2e-maestro/scripts/run-suite.sh --dry-run --jobs 2   # imprime a distribuição LPT e sai (não toca na stack)
bash e2e-maestro/scripts/run-suite.sh --jobs 2    # sobe o que faltar, roda, derruba o que subiu
bash e2e-maestro/scripts/run-suite.sh --jobs 2 --ref origin/feature/x --front-ref origin/feature/x A F   # matriz inteira na ref da feature
E2E_KEEP_WORKERS=1 bash e2e-maestro/scripts/run-suite.sh --jobs 2   # (ou --keep-workers) mantém os workers no fim
bash e2e-maestro/scripts/workers-down.sh          # derruba todos os w<k> (k>=2) achados em .runs/w*
bash e2e-maestro/scripts/workers-down.sh --only 3 # só o w3
bash e2e-maestro/scripts/workers-down.sh --all    # w<k> + Worker 1 + Postgres (db-down.sh, apaga volume)

# Rodar qualquer script avulso contra um worker: exporte as variáveis dele.
eval "$(bash e2e-maestro/scripts/workers-up.sh --env 2)"; bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/smoke_customers.yaml
```

- **Ref da API (`--ref <ref>` ou `E2E_API_REF`; a flag vence)**: `run-suite.sh --jobs N --ref origin/feature/x` e `workers-up.sh --ref origin/feature/x N` fazem cada worker que o comando subir rodar `api-start.sh --ref <ref>` (worktree detached em `$E2E_RUNS_DIR/worktrees`, removido por `api-stop.sh`/`workers-down.sh`). A ref é validada antes de subir qualquer coisa (aceita `<ref>` ou `origin/<ref>` no `API_DIR`; se a branch local e a `origin/<ref>` divergirem, usa a `origin/<ref>` e avisa; rode `git fetch` lá antes). Stack já de pé, inclusive o w1, em outra ref ou sem ref = erro e nenhum flow roda; na mesma ref (mesmo commit) é reaproveitada. O w1 nunca é subido aqui: suba-o com `api-start.sh --ref <ref>`. A ref de cada stack vem de `$E2E_RUNS_DIR/api.worktree`. Conferência avulsa: `workers-up.sh --ref <ref> --verify-ref [k]`. Sem `--ref`, os workers usam o checkout de `API_DIR` (comportamento original). **`--front-ref <ref>`** (fallback `E2E_FRONT_REF`) faz o mesmo para o front (`web-start.sh --ref`, worktree `$E2E_RUNS_DIR/worktrees/front-<ref>`, ref em `web.worktree`). Depois de subir, `workers-up.sh N` compara a versão do Flyway dos w2..N com a do w1 e aborta antes do primeiro flow se divergir (`--check-flyway <N>` avulso). `doctor.sh` imprime o SHA de API e front em uso.
- **`E2E_RUNS_DIR`**: estado por execução (pids, logs, `proxy-trace.jsonl`, `maestro-out`, `grupos-*.tsv`, `scenario-*.env`). Vindo do ambiente, vence o `.env` (vale também para `E2E_DB_NAME`, portas e `E2E_STORAGE_NAMESPACE`). Triagem de um worker: `E2E_RUNS_DIR=.runs/w2 bash e2e-maestro/scripts/triage.sh`.
- **`db-create-worker.sh <db_name>`**: cria a database extra (idempotente, nunca faz DROP). O schema nasce no boot da API do worker (Flyway), antes do primeiro `db-seed.sh --reset`.
- **Flutter Web**: cada worker roda o próprio `flutter run -d web-server` no mesmo `flutter-workshop-front`. `workers-up.sh` sobe os workers **em série** (o `flutter run` pega o startup lock do SDK e roda `pub get`); depois do boot cada instância compila em `.dart_tool/flutter_build/<hash>` próprio (o hash muda com os `--dart-define`, que diferem por worker). Flows apontam para `localhost:3000`; fora do w1 o `run-flow.sh` roda um espelho em `$E2E_RUNS_DIR/flows-mirror` com a porta trocada.
- **Distribuição (LPT dinâmico)**: não há divisão fixa. `run-suite.sh --jobs N` ordena os grupos selecionados pelo peso estimado (decrescente) e entrega cada um ao worker de menor carga acumulada (LPT — Largest Processing Time), seguido de um refinamento por movimentos/trocas entre pares que só aceita o que reduz o makespan. Peso = segundos medidos em `.runs/suite-jobs-*.tsv` + ~10 s de `db-seed --reset`/cenário por grupo:

  | Grupo | Peso (s) | Grupo | Peso (s) |
  | :--- | ---: | :--- | ---: |
  | `F` | 151 | `base` | 96 |
  | `E` | 140 | `G` | 95 |
  | `A1` | 137 | `cnpj` | 90 |
  | `A2` | 137 | `C` | 73 |
  | `ocom` | 130 | `B` | 47 |
  | `D2` | 113 | `legib` (avulso) | 35 |
  | `D1` | 109 | `ocomoff` | 30 |

  `ocom` soma os 2 reboots da API do `waha-group.sh`; `base` inclui o flow de `legib`. Ajuste `group_weight()` quando as medições mudarem. Distribuição da suíte default (65 flows): `--jobs 2` → `w1=(F A2 D2 D1 cnpj B ocomoff)` 677 s / `w2=(E A1 ocom base C G)` 671 s (0%); `--jobs 3` → 450/452/446 s (1%). Confira sem tocar na stack com `run-suite.sh --dry-run --jobs N [...]`, que imprime grupos, carga estimada e desbalanceamento; `bash e2e-maestro/scripts/test-lpt.sh` valida cobertura (65 flows sem omissão/duplicação) e desbalanceamento `< 15%` para `--jobs 1..4`.
- **`G` (faults) em paralelo**: não há mais barreira "G no w1 ao final". `G` entra no LPT como qualquer grupo e roda no worker que o recebeu, usando o proxy/DB/flows-mirror daquele worker — nada em `flows/faults/` fixa `:8086` (as falhas só mudam `$RUNS_DIR/proxy.mode`, que é por worker). Dentro do worker, `G` é o último grupo da lista. `smoke` continua sendo grupo único (não é fatiado entre workers).
- **Orçamento por flow (30 s)**: o resumo final emite `WARN: flows acima do orçamento (30s): <flow> (<Xs>), ...` para os flows medidos acima do limite de `E2E_FLOW_WARN_SECONDS` (default 30). É aviso, não muda o exit code (coordenado com WORKS-61).
- **Interrupção no meio de `--jobs N`**: cancelar o processo pai pode deixar subshells `run-suite.sh`/`maestro` rodando em background no `w1`, causando `db-seed --reset` concorrente na execução seguinte. Antes de re-rodar após cancelamento, limpe órfãos com `pkill -f '[r]un-suite.sh'; pkill -f '[m]aestro-fork/bin/maestro'`.
- **Resultado**: log por worker em `.runs/suite-w<k>.log`. Cada grupo grava `grupo rc NOVA KNOWN` no `suite-result-<ts>.tsv` do `E2E_RUNS_DIR` do worker; o paralelo consolida em `.runs/suite-result-<ts>-all.tsv` (com `G`) e em `.runs/suite-jobs-<ts>.tsv` (`worker grupo flow status duração classe`, classe `OK`/`NOVA`/`KNOWN`/`OK_KNOWN`). O resumo lista os flows `NOVA` e `KNOWN`, avisa `[quarentena] <flow> passou` e imprime o `--rerun-failed` pronto. Exit = total de falhas `NOVA` (limitado a 255; falha de seed/cenário conta 1).
- **Falhas conhecidas (`flows/known-failures.tsv`)**: colunas `flow motivo WORKS-id expira` (TAB, `expira` em YYYY-MM-DD). Flow listado que falhar sai como `KNOWN` no resumo, separado de `NOVA`; o exit conta só as `NOVA`. `check-e2e.sh` reprova entrada vencida, sem `WORKS-id` ou com flow inexistente, e emite `WARN` (sem falhar) quando o `WORKS-id` é a WI da branch atual (`*WORKS-<n>*`; `E2E_CHECK_BRANCH` ou `GITHUB_HEAD_REF` sobrescrevem o git). Cada grupo grava `grupo rc NOVA KNOWN` no `suite-result-*.tsv` (o paralelo consolida em `.runs/suite-result-<ts>-all.tsv`, incluindo `G`).
- **Re-run só dos vermelhos**: `run-suite.sh [--jobs N] [--ref X --front-ref Y] --rerun-failed <suite-result-*.tsv...>` roda de novo só os grupos com falha `NOVA` desses arquivos (um por worker ou o `-all`). Todo resumo com grupo vermelho imprime esse comando pronto.
- **WhatsApp no grupo `ocom` (Fake WAHA por worker)**: só o grupo `ocom` roda com o WhatsApp automático ligado; os demais (inclusive o `ocomoff`, que cobre os bloqueios com WhatsApp desconectado no mesmo cenário) seguem com o provider `noop` (status `DISABLED`). Antes do grupo, o `run-suite.sh` chama `scripts/waha-group.sh up` no ambiente do worker: sobe o Fake WAHA em `E2E_WAHA_PORT` (porta própria por worker; se já havia um, guarda `status`/`exists` da sessão para restaurar), aplica a sessão `WORKING` e religa a API do worker **no mesmo código**: `api-start.sh` grava em `$E2E_RUNS_DIR/api.source` o modo, o diretório e o SHA de toda API que sobe (inclusive no modo posicional do `stack-up.sh`); com `--ref` a API volta com `--ref <SHA>`, sem ref volta do mesmo diretório só se o HEAD dele ainda for esse SHA. Sem registro confiável o `up` recusa (`WAHA_SETUP_FAIL`, NOVA) em vez de cair no `API_DIR` do `.env`. A API religada usa `WHATSAPP_NOTIFICATIONS_ENABLED=true`, `WHATSAPP_PROVIDER=waha`, `WAHA_BASE_URL=http://127.0.0.1:$E2E_WAHA_PORT` e `WAHA_SESSION`/`WAHA_API_KEY` = `E2E_WAHA_SESSION`/`E2E_WAHA_API_KEY` do `.env`. Na stack padrão com `stack-up.sh --watch`, o watchdog é pausado durante o grupo e retomado no `down` (a API religada fica fora da unidade systemd; o `stack-down` a derruba pelo `api.pid`). Depois do grupo, `waha-group.sh down` religa a API sem WAHA, para o Fake WAHA que o `up` subiu (ou restaura o status anterior) e retoma o watchdog. O estado (`$E2E_RUNS_DIR/waha-group.state`) é cumulativo: `up` nunca o trunca e `down` desfaz tudo o que qualquer `up` anterior fez, mantendo só o que falhou. Ctrl-C/SIGTERM no meio do `ocom` dispara `down` pelo trap do `run-suite.sh` (e o orquestrador `--jobs N` espera os workers e roda `down` nos que ficaram pendentes). Custa dois boots da API (~20 s cada). Flow avulso: `waha-group.sh up`, `run-flow.sh …`, `waha-group.sh down` (`status` mostra o estado).
- **Cenários que chamam a API** devem usar `http://127.0.0.1:${E2E_API_PORT}` (nunca a porta fixa), senão o worker k bate na API do w1.
- **CORS por worker**: `api-start.sh` exporta `CORS_ALLOWED_ORIGINS` com `http://localhost:${E2E_WEB_PORT}` e `http://127.0.0.1:${E2E_WEB_PORT}` automaticamente.
- **Navegação intra-flow e plano de desempenho**: prefira `flows/subflows/nav_{order,new_order_lookup,customer_detail}.yaml` (sem `launchApp`) em navegações intermediárias, mantendo `boot_home`/`open_*` apenas para provas de persistência pós-reload. Histórico completo e medições em [performance-plan.md](./performance-plan.md).

---

## Isolamento de workers com portless

Duas suítes (`--jobs N`) rodando ao mesmo tempo — dois agentes, dois checkouts — colidiam nas portas fixas da tabela acima (`:8105`, `:3020`, ...). Agora cada **sessão** publica API, proxy de falhas, Flutter Web e Fake WAHA em rotas HTTPS `.localhost` próprias, com portas efêmeras locais:

```
https://w<k>-api.<sessão>.localhost      API do worker k      (loopback HTTP por baixo)
https://w<k>-proxy.<sessão>.localhost    proxy de falhas      -> BASE_URL do app
https://w<k>-web.<sessão>.localhost      Flutter Web          -> URL dos flows/Maestro
https://w<k>-waha.<sessão>.localhost     Fake WAHA            (inspeção; a API usa loopback)
```

- **Pré-requisito (uma vez por máquina):** `portless trust` — instala a CA local no SO e no NSSDB do Chrome (o Chrome headless do Maestro também precisa dela). Confira com `portless doctor`: `ok Local CA is trusted by the OS trust store`. No Linux o daemon **não precisa de root**: ele escuta HTTPS em `:443` como usuário comum quando `net.ipv4.ip_unprivileged_port_start <= 443` (este host está em `443`); se estiver em `1024`, rode `sudo sysctl -w net.ipv4.ip_unprivileged_port_start=443` ou suba o proxy em porta alta (`portless proxy start -p 1355` — as URLs passam a carregar a porta e os scripts as resolvem via `portless get`).
- **Sessão:** `E2E_SESSION_ID` ou, por default, `<diretório do checkout>-<hash6 do caminho absoluto>` — estável entre comandos, distinto entre worktrees. É ela que entra no hostname das rotas; dois checkouts nunca geram o mesmo nome. Rodando duas suítes **no mesmo checkout**, exporte `E2E_SESSION_ID` diferente para cada uma.
- **Portas:** em vez de `8085/8086/3000/3010 + k`, cada stack aloca portas livres efêmeras e grava em `E2E_RUNS_DIR/ports.env` (fonte da verdade entre comandos, reutilizada em restarts). Se a porta gravada for tomada por outra sessão enquanto a stack estava parada, `api-start.sh`/`proxy-start.sh`/`web-start.sh` realocam e re-registram a rota. Porta **exportada no ambiente** (`E2E_API_PORT=...`) continua vencendo e nunca é realocada.
- **Fiação da app:** `web-start.sh` passa `--dart-define=BASE_URL=https://w<k>-proxy.<sessão>.localhost` (o `AppConfig` aceita `https://`); `api-start.sh` monta `CORS_ALLOWED_ORIGINS` com a rota HTTPS do web **mantendo** as origens de loopback e as de `stack-up.sh --extra-origin`; o proxy responde os modos sintéticos (`502`, `403*`, preflight) com CORS para essa origem — por isso o grupo `G` (faults) funciona igual no modo portless. `run-flow.sh` abre a rota do web e exporta `E2E_WEB_URL`/`E2E_PROXY_URL`/`E2E_API_URL` resolvidos (os flows continuam espelhados em `$E2E_RUNS_DIR/flows-mirror`).
- **Como usar** (nada muda na CLI):

  ```bash
  bash e2e-maestro/scripts/workers-up.sh --env 4        # portas efêmeras + E2E_WEB_URL/E2E_PROXY_URL do w4
  bash e2e-maestro/scripts/run-suite.sh --dry-run --jobs 4
  bash e2e-maestro/scripts/run-suite.sh --jobs 4        # 4 stacks isoladas, sem colisão de porta
  portless list                                         # rotas ativas da sessão e de outras sessões
  ```

- **Opt-out (portas fixas de sempre):** `E2E_USE_PORTLESS=0 bash e2e-maestro/scripts/run-suite.sh --jobs 2`. O default é ligado quando `portless` está no PATH; sem o binário os scripts caem no modo legado automaticamente. `E2E_USE_PORTLESS=1` força o modo portless e falha se o binário não existir.
- **Teardown seletivo:** cada `*-stop.sh` remove só a rota do seu componente e `workers-down.sh` remove as que sobrarem daquela stack; a sessão inteira sai com `E2E_RUNS_DIR=.runs bash -c 'source scripts/lib.sh; e2e_routes_teardown_session'`. Nada de `portless proxy stop` nem `portless clean` nos scripts: o daemon é compartilhado e derrubá-lo quebraria qualquer outra sessão em andamento. Rotas de outra sessão (outro sufixo `<sessão>.localhost`) nunca são tocadas, nem por engano.
- **Diagnóstico:** `portless doctor` (CA, proxy, estado), `portless list` (rotas), `bash scripts/test-portless.sh` (nomes, CORS, registro/remoção seletiva e fallback — hermético, usa um stub de `portless`; `E2E_TEST_REAL_PORTLESS=1` faz também um smoke contra o binário real). `ERR_CERT_AUTHORITY_INVALID` no Maestro = `portless trust` não rodou para o usuário/Chrome atual; rota em `404` = o componente está parado (a rota é removida no stop) ou o proxy do portless caiu (`portless proxy start`, idempotente — os `*-start.sh` já o sobem quando necessário).
