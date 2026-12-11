# Suíte E2E por grupos e em paralelo

## Escolha de grupos por impacto

| Área alterada | Grupos no `run-suite.sh` |
| :--- | :--- |
| Nova OS / Acessórios / Telefones secundários | `A1 A2` (alias `A`) |
| Tipo, marca e modelo na nova OS (aviso de parecidos, modelo de outro tipo, "Sem marca"/"Sem modelo") | `cat` |
| Detalhes da OS / Datas / Pagamentos / Contatos / Revisão / Garantia | `B C D1 D2` (alias `D`) |
| Clientes / Notas / Duplicados / Merge / Tamanho da fonte | `base E` |
| CNPJ / Gênero | `cnpj` |
| Lista de OS / Filtros / Busca / Dashboard | `F` |
| Operações comerciais de OS (alertas, ciclo médio, WhatsApp, templates) | `ocom` |
| Templates/notificações com WhatsApp desconectado (bloqueios) | `ocomoff` |
| Proxy / Falhas 502 | `G` |
| Sanity check rápido (excluído da suíte padrão) | `smoke` |

- **Aliases (retrocompatibilidade da CLI):** `A` = `A1 A2` e `D` = `D1 D2`. Em `--jobs 1` o alias roda o lote inteiro num batch único; em `--jobs N` as metades viram grupos independentes e o escalonador pode mandá-las para workers diferentes.
- **`legib` foi absorvido por `base`** (`f27_tamanho_fonte_configuracoes` usa o mesmo seed `none`): a suíte default tem 70 flows e não repete o flow. `legib` continua aceito avulso; passar `base legib` junto emite aviso e ignora o `legib` (não duplica).

### Escolha automática por diff (`e2e-impactado.sh`)

`bash e2e-maestro/scripts/e2e-impactado.sh` (WORKS-66) traduz o diff nos grupos acima. Sem flags novas ele mantém o comportamento antigo (só identifiers de `Semantics` removidos/renomeados no front); com `--groups`/`--groups-only` ele soma o mapeamento de caminhos do `flutter-workshop-front`, do `workshop_rest_api` e do próprio `e2e-maestro`.

```bash
# Relatório completo (identifiers + caminho -> grupos) para a seção "E2E impactado" do PR
bash e2e-maestro/scripts/e2e-impactado.sh --range origin/feature/<mod>..HEAD \
  --api ../workshop_rest_api --groups

# Só os grupos (uma linha, ordem canônica do --list): pronto para o run-suite.sh
bash e2e-maestro/scripts/run-suite.sh \
  $(bash e2e-maestro/scripts/e2e-impactado.sh --range origin/feature/<mod>..HEAD \
      --api ../workshop_rest_api --groups-only)

# Em CI, a partir da lista de caminhos (sem git diff)
git diff --name-only origin/feature/<mod>...HEAD \
  | bash e2e-maestro/scripts/e2e-impactado.sh --files - --groups-only
```

Mapeamento implementado (primeiro match vence; `--front`/`--api`/`--files` escolhem a origem):

| Caminho alterado | Grupos |
| :--- | :--- |
| `lib/pages/service_orders/new_order/` | `A1 A2 cat` |
| `lib/repositories/catalog/`, `lib/{models,services}/types_brands_models/` | `A1 A2 E F cat` |
| `lib/pages/service_orders/details/` | `B C D1 D2` |
| `lib/pages/service_orders/list/` | `F` |
| `lib/{services,repositories}/service_order/`, `lib/models/service_order/` | `A1 A2 B C D1 D2 F cat` |
| `lib/pages/customers/` (`customer_register` soma `A1`), `Customer*` da API | `base cnpj E F` |
| `lib/pages/customer_devices/`, `lib/widgets/{customer_device,device_details}/`, `CustomerDevice*` da API | `A1 A2 E` |
| `lib/pages/home/`, `DeviceStatistics*` e alertas operacionais da API | `F ocom` |
| `lib/pages/settings/messages/`, `whatsapp`/`notification` (front e API) | `ocom ocomoff` |
| `lib/pages/settings/` (tamanho da fonte) | `base` |
| `flows/<flow>.yaml` / `flows/subflows/<subflow>.yaml` | grupos do flow (ou dos flows que incluem o subflow) na matriz |
| `flows/faults/` | `G` |
| `lib/core/`, `lib/main.dart`, `lib/app_route.dart`, `lib/services/auth/`, `pubspec.*`, boot (`lib/pages/{setup,splash,bootstrap_error,config_error}`) | matriz completa |
| `db/migration/` (API), `scripts/`, `db/` (seeds/cenários), `flows/config.yaml`, `build.gradle*`, `apps/api/src/main/resources/*` | matriz completa |
| caminho de código que o mapa não conhece | matriz completa (fail-safe) |
| `docs/`, `*.md`, `test/` (front), `src/test/` (API) | nenhum grupo — `--groups-only` cai no fallback `smoke` |

- **Nunca pular cobertura por dúvida:** arquivo transversal ou caminho de código fora do mapa força a matriz completa. `--groups-only` nunca imprime lista vazia (lista vazia em `run-suite.sh $(...)` viraria a matriz inteira): sem alteração de código do app, a saída é `smoke` (sanidade barata).
- **Sub-PR:** rode `--groups-only` e passe o resultado ao `run-suite.sh` (1–2 min no caminho comum) e registre os grupos no relatório do PR. **Fechamento do Module na `main`:** a matriz completa continua obrigatória (`bash e2e-maestro/scripts/run-matrix.sh --jobs 4`, ou `run-suite.sh --jobs 4` se o `w1` já estiver de pé).
- `--groups-only` sempre sai com `0` (é uso dentro de `$(...)`); o modo legado (sem flags novas) mantém `1` quando algum flow usa um identifier removido. O mapa é validado por `bash e2e-maestro/scripts/test-e2e-impactado.sh`, que roda no `check-e2e.sh`.

---

### Bootstrap único em worktrees (`run-matrix.sh`)

Para rodar a suíte paralela sem subir/derrubar o Worker 1 manualmente, use `scripts/run-matrix.sh`:

```bash
bash e2e-maestro/scripts/run-matrix.sh --jobs 4 \
  [--api-dir /caminho/api --front-dir /caminho/front --session <id>] [<grupos>]
```

O wrapper verifica se `w1` (`api`, `proxy`, `web`) já está saudável, sobe apenas os componentes faltantes, executa `run-suite.sh --jobs N` e derruba no `EXIT` somente o que ele próprio subiu (sem nunca chamar `db-up`/`db-down`/`stack-down` no container `e2e-maestro-db`).

---

`run-suite.sh --jobs N` (N = 1..6; default 1 = sequencial, comportamento original) roda os grupos em até 6 stacks completas no mesmo host. O Worker 1 é a stack do quickstart; os demais compartilham só os containers Postgres (`:5545`) e S3 das fotos (`:7070`), cada um com database e bucket próprios (`workshop_db_w<k>` / `e2e-photos-w<k>`).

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
- **`db-create-worker.sh <db_name>`**: cria a database extra (idempotente, nunca faz DROP). O schema nasce no boot da API do worker (Flyway), antes do primeiro `db-seed.sh --reset`. Junto dela, `workers-up.sh` cria o bucket das fotos do worker (`s3-bucket.sh e2e-photos-w<k>`, idempotente).
- **Flutter Web**: por default (`E2E_WEB_MODE=profile`, WORKS-68) o front é buildado **uma vez por SHA** (`flutter build web --profile`, cache compartilhado) e cada worker sobe só um servidor estático (`scripts/web-server.py`) na própria porta — não há compilação por worker. Com `E2E_WEB_MODE=dev` cada worker volta a rodar o próprio `flutter run -d web-server` no mesmo `flutter-workshop-front`; `workers-up.sh` sobe os workers **em série** (o `flutter run` pega o startup lock do SDK e roda `pub get`), e cada instância compila em `.dart_tool/flutter_build/<hash>` próprio (o hash muda com os `--dart-define`, que diferem por worker). Flows apontam para `localhost:3000`; fora do w1 o `run-flow.sh` roda um espelho em `$E2E_RUNS_DIR/flows-mirror` com a porta trocada. Detalhes em [Flutter Web: build único cacheado por SHA](#flutter-web-build-único-cacheado-por-sha).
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
  | `cat` | 80 | | |

  `ocom` soma os 2 reboots da API do `waha-group.sh`; `base` inclui o flow de `legib`. Ajuste `group_weight()` quando as medições mudarem. Distribuição da suíte default (70 flows): `--jobs 2` → `w1=(F A1 D2 D1 cnpj C B)` 720 s / `w2=(E A2 base cat ocomoff G ocom)` 708 s (1%); `--jobs 3` → 474/475/479 s (1%). Confira sem tocar na stack com `run-suite.sh --dry-run --jobs N [...]`, que imprime grupos, carga estimada e desbalanceamento; `bash e2e-maestro/scripts/test-lpt.sh` valida cobertura (70 flows sem omissão/duplicação), desbalanceamento `< 15%` para `--jobs 1..4` e as regras do `ocom` (último da fila, fora do w1, depois do `ocomoff`).
- **`G` (faults) em paralelo**: não há mais barreira "G no w1 ao final". `G` entra no LPT como qualquer grupo e roda no worker que o recebeu, usando o proxy/DB/flows-mirror daquele worker — nada em `flows/faults/` fixa `:8086` (as falhas só mudam `$RUNS_DIR/proxy.mode`, que é por worker). Dentro do worker, `G` é o último grupo da lista. `smoke` continua sendo grupo único (não é fatiado entre workers).
- **Orçamento por flow (30 s)**: o resumo final emite `WARN: flows acima do orçamento (30s): <flow> (<Xs>), ...` para os flows medidos acima do limite de `E2E_FLOW_WARN_SECONDS` (default 30). É aviso, não muda o exit code (coordenado com WORKS-61).
- **Interrupção no meio de `--jobs N`**: cancelar o processo pai pode deixar subshells `run-suite.sh`/`maestro` rodando em background no `w1`, causando `db-seed --reset` concorrente na execução seguinte. Antes de re-rodar após cancelamento, limpe órfãos com `pkill -f '[r]un-suite.sh'; pkill -f '[m]aestro-fork/bin/maestro'`.
- **Resultado**: log por worker em `.runs/suite-w<k>.log`. Cada grupo grava `grupo rc NOVA KNOWN` no `suite-result-<ts>.tsv` do `E2E_RUNS_DIR` do worker; o paralelo consolida em `.runs/suite-result-<ts>-all.tsv` (com `G`) e em `.runs/suite-jobs-<ts>.tsv` (`worker grupo flow status duração classe`, classe `OK`/`NOVA`/`KNOWN`/`OK_KNOWN`). O resumo lista os flows `NOVA` e `KNOWN`, avisa `[quarentena] <flow> passou` e imprime o `--rerun-failed` pronto. Exit = total de falhas `NOVA` (limitado a 255; falha de seed/cenário conta 1).
- **Falhas conhecidas (`flows/known-failures.tsv`)**: colunas `flow motivo WORKS-id expira` (TAB, `expira` em YYYY-MM-DD). Flow listado que falhar sai como `KNOWN` no resumo, separado de `NOVA`; o exit conta só as `NOVA`. `check-e2e.sh` reprova entrada vencida, sem `WORKS-id` ou com flow inexistente, e emite `WARN` (sem falhar) quando o `WORKS-id` é a WI da branch atual (`*WORKS-<n>*`; `E2E_CHECK_BRANCH` ou `GITHUB_HEAD_REF` sobrescrevem o git). Cada grupo grava `grupo rc NOVA KNOWN` no `suite-result-*.tsv` (o paralelo consolida em `.runs/suite-result-<ts>-all.tsv`, incluindo `G`).
- **Re-run só dos vermelhos**: `run-suite.sh [--jobs N] [--ref X --front-ref Y] --rerun-failed <suite-result-*.tsv...>` roda de novo só os grupos com falha `NOVA` desses arquivos (um por worker ou o `-all`). Todo resumo com grupo vermelho imprime esse comando pronto.
- **WhatsApp no grupo `ocom` (Fake WAHA por worker)**: só o grupo `ocom` roda com o WhatsApp automático ligado; os demais (inclusive o `ocomoff`, que cobre os bloqueios com WhatsApp desconectado no mesmo cenário) seguem com o provider `noop` (status `DISABLED`). Antes do grupo, o `run-suite.sh` chama `scripts/waha-group.sh up` no ambiente do worker: sobe o Fake WAHA em `E2E_WAHA_PORT` (porta própria por worker; se já havia um, guarda `status`/`exists` da sessão para restaurar), aplica a sessão `WORKING` e religa a API do worker **no mesmo código**: `api-start.sh` grava em `$E2E_RUNS_DIR/api.source` o modo, o diretório e o SHA de toda API que sobe (inclusive no modo posicional do `stack-up.sh`); com `--ref` a API volta com `--ref <SHA>`, sem ref volta do mesmo diretório só se o HEAD dele ainda for esse SHA. Sem registro confiável o `up` recusa (`WAHA_SETUP_FAIL`, NOVA) em vez de cair no `API_DIR` do `.env`. A API religada usa `WHATSAPP_NOTIFICATIONS_ENABLED=true`, `WHATSAPP_PROVIDER=waha`, `WAHA_BASE_URL=http://127.0.0.1:$E2E_WAHA_PORT` e `WAHA_SESSION`/`WAHA_API_KEY` = `E2E_WAHA_SESSION`/`E2E_WAHA_API_KEY` do `.env`. Na stack padrão com `stack-up.sh --watch`, o watchdog é pausado durante o grupo e retomado no `down` (a API religada fica fora da unidade systemd; o `stack-down` a derruba pelo `api.pid`). Depois do grupo, `waha-group.sh down` religa a API sem WAHA, para o Fake WAHA que o `up` subiu (ou restaura o status anterior) e retoma o watchdog. O estado (`$E2E_RUNS_DIR/waha-group.state`) é cumulativo: `up` nunca o trunca e `down` desfaz tudo o que qualquer `up` anterior fez, mantendo só o que falhou. Ctrl-C/SIGTERM no meio do `ocom` dispara `down` pelo trap do `run-suite.sh` (e o orquestrador `--jobs N` espera os workers e roda `down` nos que ficaram pendentes). Custa dois boots da API (~20 s cada) — num worker efêmero o `down` pula o segundo reboot (ver *Grupo ocom (Fake WAHA) e teardown efêmero*, no fim deste arquivo). Flow avulso: `waha-group.sh up`, `run-flow.sh …`, `waha-group.sh down` (`status` mostra o estado).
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

---

## Flutter Web: build único cacheado por SHA

`web-start.sh` escolhe o modo por `E2E_WEB_MODE`:

| `E2E_WEB_MODE` | O que sobe | Quando usar |
| :--- | :--- | :--- |
| `profile` (**default**) | UM `flutter build web --profile` por SHA do front, cacheado em disco, servido por worker pelo `scripts/web-server.py` | suíte normal e `--jobs N`: o front não recompila por worker e o cache hit sobe em < 3 s |
| `dev` | `flutter run -d web-server` por worker (caminho legado, `--dart-define` por worker) | hot reload/inspeção manual do dev server |

- **Cache:** `${XDG_CACHE_HOME:-$HOME/.cache}/e2e-maestro/web-builds/<chave>/` (override `E2E_WEB_CACHE_DIR`, usado pelos testes). A chave é o SHA do HEAD do checkout/worktree; com alterações locais vira `<sha>-dirty<hash12>` (`git status --porcelain` + `git diff` + `git diff --cached` — o mesmo contrato do bootJar em `api-start.sh`): um arquivo untracked não ignorado invalida, um arquivo ignorado (`build/`) não. `web-start.sh --print-cache-key [--ref <ref>] [diretório]` imprime a chave sem compilar nada.
- **Um build por chave:** o build roda sob `flock` em `<cache>/.build-<chave>.lock` e só aparece no cache por `mv` atômico — workers/sessões paralelos no mesmo SHA nunca compilam duas vezes nem servem um bundle incompleto, e um build que falha não deixa `<cache>/<chave>` parcial. O cache é da máquina (compartilhado entre checkouts/sessões), então voltar a um SHA já rodado é cache hit imediato.
- **Sem `--dart-define` de runtime no build:** o build cacheado recebe só `--profile`, nunca `BASE_URL`/`DEV_API_KEY`/`STORAGE_NAMESPACE`/`RESET_STORAGE`. Esses valores chegam por `window.__E2E_CONFIG__` (`baseUrl`, `devApiKey`, `storageNamespace`, `resetStorageOnBoot`, `enableWebSemantics: true`), injetado no `index.html` **em memória** pelo `web-server.py` e lido pelo `AppConfig.fromEnvironment` fora do release. É isso que deixa `--no-dev-key` (chave omitida do objeto), `--keep-storage` (`resetStorageOnBoot: false`) e o proxy de cada worker usarem o MESMO build.
- **Servidor:** `scripts/web-server.py` (só stdlib) serve a pasta do build no host/porta do worker, com `Cache-Control: no-store` no `index.html` (e nos arquivos de boot) para o Chrome/Maestro nunca reaproveitar a config de um start anterior, MIME correto para `.js`/`.mjs`/`.wasm`/`.json`/`.css`/`.woff2`/`.ttf`/… e fallback de rota de SPA para o `index.html`. O `index.html` do cache nunca é reescrito no disco.
- **Segredo fora de argv:** o config de runtime (que pode conter `devApiKey`) é gravado em `$E2E_RUNS_DIR/web.runtime-config.json` com modo `0600` e lido pelo servidor por arquivo/env — nunca por linha de comando (não aparece em `ps`) e nunca no `web.log` (o log lista só as chaves do objeto). `web-stop.sh` apaga o arquivo.
- **`--ref`/`--front-ref` continuam iguais:** o worktree detached da ref é criado como antes (é dele que sai a chave do build) e `$E2E_RUNS_DIR/web.worktree` continua gravado, então `workers-up.sh --front-ref <ref> --verify-ref` e o `doctor.sh` seguem funcionando — inclusive no cache hit, que só serve o bundle já presente.
- **Opt-out:** `E2E_WEB_MODE=dev bash e2e-maestro/scripts/web-start.sh` (ou `E2E_WEB_MODE=dev` no `.env`) volta ao caminho legado; um valor desconhecido sai com código `2` e mensagem explícita.
- **Testes:** `bash e2e-maestro/scripts/test-web-profile.sh` cobre chave limpa/suja/`--ref`, injeção com e sem `devApiKey`, `Cache-Control: no-store`, MIME, cache hit < 3 s, concorrência (1 build para 2 workers), `ps`/log sem a chave, `web-stop.sh` e o caminho `dev` — hermético (sem Flutter, sem banco, sem stack) e rodando no `check-e2e.sh` (passo 4k).

---

## Grupo ocom (Fake WAHA) e teardown efêmero

`ocom` é o único grupo que precisa do WhatsApp automático ligado: antes dele o
`run-suite.sh` roda `scripts/waha-group.sh up` (Fake WAHA em `E2E_WAHA_PORT` + API do
worker religada com `WHATSAPP_PROVIDER=waha`) e depois `waha-group.sh down` devolve a API
ao modo `noop`. Isso custa **dois boots da API** (~20 s cada) por execução do grupo.

Num worker que a suíte vai destruir em seguida, o segundo boot não serve a ninguém.
Por isso (WORKS-69):

- **`ocom` é sempre o ÚLTIMO grupo da fila do worker** que o recebe. O escalonador
  (`lpt_schedule`) move ele para o fim da lista depois de fechar a distribuição; `G`
  (faults do proxy) fica imediatamente antes dele — nada roda depois do `ocom`, então
  ninguém herda uma API com WAHA nem o proxy mexido.
- **Com 2+ workers ativos, `ocom` sai do `w1`**: o `w1` é o único worker que a suíte
  nunca derruba (é o que o desenvolvedor mantém no ar), então lá o teardown é sempre
  completo. O escalonador troca/move o `ocom` para um worker `k >= 2` (worker efêmero)
  aceitando só o movimento que minimize makespan, mantendo o desbalanceamento baixo.
  Com um único worker ativo nada muda: o `ocom` roda no fim da fila do `w1`.
- **`ocom` é o último e o worker é efêmero → teardown sem reboot.** O filho do worker
  recebe `E2E_SUITE_WORKER_EPHEMERAL=1` do orquestrador (só para `k >= 2` que este
  comando subiu do zero e vai derrubar no `EXIT`) e, sendo o `ocom` o último grupo da
  fila, exporta `E2E_WAHA_SKIP_TEARDOWN_REBOOT=1` no `waha-group.sh down`: o Fake WAHA é
  derrubado, `waha-group.state` é limpo, mas a API **não** é religada em `noop` — ela cai
  junto com o worker no `workers-down.sh`. **1 boot da API economizado** por execução
  paralela que roda `ocom` (o resumo do worker loga
  `ocom é o último grupo do wN (worker efêmero): o teardown NÃO religa a API sem WAHA`).
- **`w1`, worker reutilizado e CLI manual mantêm o teardown completo.** O reboot de
  restauração só é pulado quando as três condições valem juntas: último grupo da fila,
  worker efêmero (`k >= 2`, API subida por esta execução) e sem `--keep-workers`. Em
  `--jobs 1`, em worker que já estava no ar (a API é reaproveitada e não é derrubada), com
  `E2E_KEEP_WORKERS=1`/`--keep-workers` (o worker continua de pé depois) ou em uso manual
  (`waha-group.sh up … down`) o `down` religa a API em `noop` como sempre. O caminho de
  exceção (worker morto sem trap, que o orquestrador conserta no `cleanup`) usa a mesma
  regra: só pula o reboot no worker que está sendo derrubado.
- **Cuidado com o `ocomoff`.** Ele cobre os bloqueios com WhatsApp **desconectado** e
  exige a API em `noop`. Como o `ocom` é sempre o último, um worker que recebe os dois
  roda `ocomoff` **antes** e `ocom` **depois** (`test-lpt.sh` reprova qualquer plano que
  coloque `ocomoff` depois do `ocom`). Nunca inverta isso à mão: `ocomoff` depois de um
  `ocom` com reboot pulado rodaria contra a API com WAHA e falharia por motivo falso.
- **Peso do `ocom` no plano**: continua contando os 2 boots (`group_weight` = 130 s) — o
  valor é conservador de propósito, para o LPT nunca subestimar o grupo num worker que
  ainda vai restaurar a API (`w1`, `--keep-workers`, `--jobs 1`). O ganho real aparece no
  tempo medido do worker, não no plano.
- **Testes** (não tocam na stack): `bash e2e-maestro/scripts/test-lpt.sh` valida as regras
  de ordem/alocação do `ocom` no escalonador e `bash e2e-maestro/scripts/tests/test-waha-teardown.sh`
  valida o `down` com `E2E_WAHA_SKIP_TEARDOWN_REBOOT=1` e sem a variável (stubs em cópia
  temporária: `api-start.sh`/`api-stop.sh`/`waha-mock-stop.sh` não são executados de
  verdade). Os dois rodam dentro do `bash e2e-maestro/scripts/check-e2e.sh` (passos 4f/4g).
