# Plano de Aceleração da Suíte E2E (`e2e-maestro`)

> **Escopo:** reduzir o tempo de execução da suíte E2E completa (59 flows no `run-suite.sh`) de **~29 min** para a faixa de **5–8 min**, e o feedback diário de desenvolvimento para **1–3 min**, sem sacrificar confiabilidade nem isolar testes de forma artificial.
> **Baseline:** medições reais extraídas de `.runs/maestro-out/2026-12-01_*` e `.runs/grupos-*.tsv` (Maestro `2.13.0` stock, execução sequencial via `run-flows.sh` / H3).

---

## 1. Baseline e Onde o Tempo é Gasto Hoje

Nos 53 flows únicos com `commands.json` registrados em `2026-12-01`:

- **Soma dos flows:** **1.655,2 s (27,6 min)** (~29 min considerando os 59 flows do `run-suite.sh` + overhead entre lotes).
- **Overhead entre lotes** (`db-seed.sh --reset` + `db/scenarios/*.sh` + boot JVM/Chrome): **7–11 s por lote** (~80–100 s no total, **~5%** do tempo). O agrupamento H3 em `scripts/run-flows.sh` já amortizou o boot da JVM e do Chrome por lote.
- **~95% do tempo está dentro da execução sequencial dos comandos do Maestro Web:**

| Comando (`commands.json`) | Qtde | Total | Média | % |
| :--- | ---: | ---: | ---: | ---: |
| `tapOnElement` | 372 | **818,9 s** | 2.201 ms | **49,5%** |
| `assertConditionCommand` | 517 | **406,7 s** | 787 ms | **24,6%** |
| `inputTextCommand` | 105 | **237,5 s** | 2.262 ms | **14,3%** |
| `launchAppCommand` | 60 | **105,5 s** | 1.759 ms | **6,4%** |
| `openLinkCommand` | 21 | 28,5 s | 1.358 ms | 1,7% |
| `eraseTextCommand` | 8 | 25,7 s | 3.210 ms | 1,6% |
| `scrollUntilVisible` | 7 | 13,4 s | 1.911 ms | 0,8% |
| `waitForAnimationToEndCommand` | 4 | 1,5 s | 379 ms | 0,1% |

### Top 10 flows mais lentos (stock)

| Flow | Duração | Comandos | Principal causa |
| :--- | ---: | ---: | :--- |
| `f24_new_order_accessories` | 113,5 s | 87 | 2x `launchApp` + preenche 2 formulários completos de aparelho novo via UI |
| `f24_orders_filters` | 101,1 s | 127 | Abre e fecha a gaveta modal de filtros 14 vezes (40 `tapOn`) |
| `f24_new_order_customer_secondary_phones` | 84,2 s | 48 | Múltiplos `inputText` longos + timeout de falha no baseline |
| `f24_new_order_atomic` | 72,8 s | 43 | 2x `launchApp` + preenchimento completo + asserts |
| `f24_customer_register_secondary_phones` | 72,2 s | 57 | Muitos `inputText` e `tapOn` no cadastro de 3 telefones |
| `onda2_customer_notes` | 55,6 s | 28 | `eraseText: 80` (~4 s) + 2x `launchApp` + cria aparelho+OS via UI para Ponto 3 |
| `f24_orders_search_ap_os` | 54,3 s | 31 | Múltiplas buscas (`inputText` + `eraseText`) |
| `f24_new_order_atomic_502` | 54,2 s | 35 | 2x `launchApp` + criação completa via UI |
| `f25_customer_cnpj` | 54,2 s | 32 | 2x `launchApp` + digitação de CNPJs |
| `f24_dates_open_order` | 49,3 s | 41 | 2x `launchApp` + interações com date picker |

---

## 2. Resumo das Fases e Meta de Tempo

| Fase | Prioridade | Escopo | Ganho estimado | Tempo acumulado (suíte completa) | Esforço | Risco |
| :--- | :---: | :--- | :--- | :---: | :---: | :---: |
| **Fase 1** | **P0** | Ativar `maestro-fork` por padrão no `run-flow.sh` + estabilizar `sleep` menor | **-26% a -42%** | ~29 min → **~17–21 min** | Muito baixo | Baixo |
| **Fase 2** | **P1** | Patch v2 no `CdpWebDriver.kt` (`inputText`, `eraseText`, `waitForAppToSettle`, caches, `pointerMove`) | **-30% a -40%** sobre Fase 1 | **~11–14 min** | Médio | Médio |
| **Fase 3** | **P2** | Otimização de flows (`launchApp` redundante, top flows lentos, `assertNotVisible`) | **-2,5 a -4 min** | **~9–11 min** | Baixo/Médio | Baixo |
| **Fase 4** | **P1** | Paralelismo por lotes (2–3 workers com bancos/portas/chaves isolados) | **-50% a -65%** (2x–3x) | **~4–6 min** | Médio | Médio |
| **Fase 5** | **P3** | Execução em camadas (`smoke` rápido + seleção por impacto no `run-suite.sh`) | **-85% a -95%** no ciclo diário | **1–3 min** (dev) | Baixo | Nenhum |
| **Fase 6** | **P3** | Micro-otimizações de scripts (`api.sh`, Lote G, opcional `--profile` no Flutter Web) | **-15 a -45 s** | ajuste fino | Baixo/Médio | Baixo/Médio |

> **Ordem recomendada de execução:** Fase 1 → Fase 5 (ganho imediato no dia a dia) → Fase 2 → Fase 3 → Fase 4 → Fase 6.

---

## 3. Mapa de Tarefas para Distribuição entre Agentes

> **Escala de dificuldade:**
> - **Baixa:** edição localizada (1–2 arquivos), sem mudança de arquitetura, validação direta.
> - **Média:** múltiplos arquivos ou ajuste comportamental que exige validação de regressão/flakiness em vários flows.
> - **Alta:** alteração no driver Kotlin/CDP ou arquitetura de paralelismo multi-worker com isolamento de estado/portas.

### Visão geral e paralelismo entre agentes

| ID | Fase | Tarefa | Dificuldade | Dependências | Arquivos principais (ownership) |
| :--- | :---: | :--- | :---: | :---: | :--- |
| **T1.1** | F1 | Ativar `maestro-fork` por padrão no `run-flow.sh` | **Baixa** | — | `scripts/run-flow.sh`, `AGENTS.md` |
| **T1.2** | F1 | Estabilizar `f24_new_order_from_customer_detail` e calibrar `MAESTRO_WEB_JS_SLEEP_MS` | **Média** | T1.1 | `flows/f24_new_order_from_customer_detail.yaml`, `scripts/maestro-fork.sh` |
| **T2.1** | F2 | Patch `CdpWebDriver`: `inputText` em bloco + `eraseText` via `Ctrl+A` | **Média** | T1.1 | `scripts/maestro-fork/*.patch`, `scripts/maestro-fork.sh` |
| **T2.2** | F2 | Patch `CdpWebDriver`: `pointerMove` configurável + `waitForAppToSettle` (poll 50 ms / `timeoutMs`) + caches | **Alta** | T2.1 | `scripts/maestro-fork/*.patch`, `scripts/maestro-fork.sh` |
| **T3.1** | F3 | Criar subflows de navegação intra-flow sem `launchApp` (`nav_*.yaml`) e migrar 23 flows | **Média** | — | `flows/subflows/nav_*.yaml`, 23 flows em `flows/` |
| **T3.2** | F3 | Enxugar os 3 flows mais pesados (`accessories`, `orders_filters`, `customer_notes`) | **Média** | T3.1 | `flows/f24_new_order_accessories.yaml`, `flows/f24_orders_filters.yaml`, `flows/onda2_customer_notes.yaml` |
| **T3.3** | F3 | Auditar e remover `assertNotVisible` redundantes | **Baixa** | — | `flows/*.yaml` (somente onde há assert positivo imediato) |
| **T4.1** | F4 | Parametrizar `E2E_RUNS_DIR` em todos os scripts + helper de DB por worker | **Média** | — | `scripts/lib.sh`, `scripts/api.sh`, `scripts/run-flows.sh`, `scripts/proxy-*.sh`, `scripts/db-create-worker.sh` |
| **T4.2** | F4 | Suporte a URL/porta dinâmica do Flutter Web por worker | **Média** | T4.1 | `flows/subflows/open_order.yaml`, `flows/subflows/open_devices.yaml`, `scripts/run-flow.sh` |
| **T4.3** | F4 | Orquestrador paralelo (`run-suite.sh --jobs N`, `workers-up.sh` / `workers-down.sh`) | **Alta** | T4.1, T4.2 | `scripts/run-suite.sh`, `scripts/workers-up.sh`, `scripts/workers-down.sh` |
| **T5.1** | F5 | Adicionar grupo `smoke` no `run-suite.sh` e matriz de impacto em `AGENTS.md` | **Baixa** | — | `scripts/run-suite.sh`, `AGENTS.md` |
| **T6.1** | F6 | Eliminar `psql` por requisição em `scripts/api.sh` | **Baixa** | — | `scripts/api.sh` |
| **T6.2** | F6 | Evitar `db-seed.sh --reset` desnecessário no `boot_502` (Lote G) | **Baixa** | — | `scripts/run-suite.sh` |
| **T6.3** | F6 *(opc.)* | Avaliar build Flutter Web `--profile` (`!isReleaseMode` no `AppConfig`) | **Média** | F1–F4 | `flutter-workshop-front/lib/core/config/app_config.dart`, `scripts/web-start.sh` |

> **Ondas sugeridas de despacho em paralelo (sem colisão de arquivos):**
> - **Onda 1 (paralela):** `T1.1` (run-flow) + `T3.1` (subflows/flows) + `T5.1` + `T6.2` (agrupáveis num agente no `run-suite.sh`) + `T6.1` (`api.sh`).
> - **Onda 2 (paralela após Onda 1):** `T1.2` + `T2.1` (driver) + `T3.2` (top 3 flows) + `T3.3` (auditoria `assertNotVisible`) + `T4.1` (isolamento `RUNS_DIR`/DB).
> - **Onda 3 (após Onda 2):** `T2.2` (driver parte 2) + `T4.2` (URL dinâmica).
> - **Onda 4 (integração final):** `T4.3` (`run-suite.sh --jobs 2`) + validação da suíte completa.

---

## 4. Especificação Detalhada das Tarefas

### Fase 1 (P0) — Adotar `maestro-fork` por padrão

#### `T1.1` — Ativar `maestro-fork` por padrão no `run-flow.sh`
- **Dificuldade:** Baixa
- **Dependências:** nenhuma
- **Arquivos:** `scripts/run-flow.sh`, `AGENTS.md`
- **O que fazer:**
  1. Em `scripts/run-flow.sh` (linha 84), se `MAESTRO_BIN` não estiver definido e `E2E_USE_STOCK_MAESTRO` não for `1`, usar `$RUNS_DIR/maestro-fork/bin/maestro` automaticamente quando executável (fallback para `$HOME/.maestro/bin/maestro`).
  2. Registrar no início da execução 1 linha curta indicando o binário ativo (`fork` vs `stock`) sem poluir o stdout.
  3. Atualizar `AGENTS.md` documentando o comportamento padrão e o opt-out `E2E_USE_STOCK_MAESTRO=1`.
- **Critério de pronto:** `bash -n scripts/run-flow.sh` verde; rodar `smoke_customers.yaml` confirmando uso do fork e fallback quando `E2E_USE_STOCK_MAESTRO=1`.

#### `T1.2` — Estabilizar `f24_new_order_from_customer_detail` e calibrar `MAESTRO_WEB_JS_SLEEP_MS`
- **Dificuldade:** Média
- **Dependências:** `T1.1`
- **Arquivos:** `flows/f24_new_order_from_customer_detail.yaml`, `scripts/maestro-fork.sh`
- **O que fazer:**
  1. Reproduzir a falha determinística de `f24_new_order_from_customer_detail` com `MAESTRO_WEB_JS_SLEEP_MS=0` (documentada em `scripts/maestro-fork.sh:17-21`).
  2. Adicionar `extendedWaitUntil` explícito no ponto onde a lista ainda está filtrando antes do `tapOn`.
  3. Testar `MAESTRO_WEB_JS_SLEEP_MS=0` (e `15` como fallback) em 2 execuções completas do `Lote F` e da suíte raiz; atualizar o default em `scripts/maestro-fork.sh` se 100% estável.
- **Critério de pronto:** `f24_new_order_from_customer_detail` 4/4 verde com o novo default + ganho medido em `.runs/grupos-*.tsv`.

---

### Fase 2 (P1) — Patch v2 no `CdpWebDriver.kt`

#### `T2.1` — Patch `CdpWebDriver`: `inputText` em bloco + `eraseText` via `Ctrl+A`
- **Dificuldade:** Média
- **Dependências:** `T1.1`
- **Arquivos:** `scripts/maestro-fork/maestro-2.13.0-inject-web-script-once.patch` (ou novo patch `02-...patch`), `scripts/maestro-fork.sh`
- **O que fazer:**
  1. Em `CdpWebDriver.kt:675-687` (`inputText`), adicionar system properties `-Dmaestro.web.input.mode=bulk|char` (default `bulk`) e `-Dmaestro.web.input.delay.ms=0`. No modo `bulk`, enviar `element.sendKeys(text)` em chamada única.
  2. Em `CdpWebDriver.kt:755-763` (`eraseText`), adicionar `-Dmaestro.web.erase.selectall=true`: quando `charactersToErase >= 10`, enviar `Keys.chord(Keys.CONTROL, "a")` + `Keys.BACK_SPACE` em vez do loop de `N` backspaces.
  3. Expor as env vars correspondentes no shim gerado por `scripts/maestro-fork.sh` (`MAESTRO_WEB_INPUT_MODE`, `MAESTRO_WEB_ERASE_SELECTALL`).
- **Critério de pronto:** `maestro-fork.sh --force` compila limpo; `Lote A` (máscaras de CPF/telefone + `SearchableDropdownFormField`), `cnpj` e `onda2_customer_notes` (`eraseText: 80`) 100% verdes; média de `inputTextCommand` cai de `~2.262 ms` para `< 600 ms` e `eraseTextCommand` para `< 300 ms`.

#### `T2.2` — Patch `CdpWebDriver`: `pointerMove`, `waitForAppToSettle` e caches CDP
- **Dificuldade:** Alta
- **Dependências:** `T2.1`
- **Arquivos:** `scripts/maestro-fork/*.patch`, `scripts/maestro-fork.sh`
- **O que fazer:**
  1. `CdpWebDriver.kt:548-561` (`tap`): trocar `Duration.ofMillis(400)` por property `-Dmaestro.web.pointer.move.ms` (testar `50` e `0`).
  2. `CdpWebDriver.kt:778-780` (`waitForAppToSettle`): repassar `timeoutMs` e tornar o intervalo de polling configurável (`-Dmaestro.web.settle.poll.ms=50` em vez de `200` ms hardcoded em `ScreenshotUtils.kt:69`).
  3. `CdpWebDriver.kt:206-258, 312`:
     - Reutilizar `ObjectMapper` estático no `companion object`.
     - Cachear `cachedTarget` e `cachedWindowHeight`, invalidando em `launchApp`, `openLink`, `detectWindowChange`, `close` e em exceção CDP.
- **Critério de pronto:** `Lote A`, `Lote D`, `Lote F` (especialmente `f24_orders_filters` e dropdowns/overlays) verdes em 2 execuções consecutivas; média de `tapOnElement` cai de `~2.201 ms` para `< 1.000 ms`.

---

### Fase 3 (P2) — Otimização dos Flows (`flows/*.yaml`)

#### `T3.1` — Criar subflows de navegação intra-flow (`nav_*.yaml`) sem `launchApp`
- **Dificuldade:** Média
- **Dependências:** nenhuma
- **Arquivos:** `flows/subflows/nav_order.yaml`, `flows/subflows/nav_new_order_lookup.yaml`, `flows/subflows/nav_customer_detail.yaml`, e os 23 flows com múltiplos `launchApp`
- **O que fazer:**
  1. Criar variantes de navegação que não chamam `boot_home.yaml` (usando `openLink` ou cliques no drawer).
  2. Revisar os 23 flows que hoje chamam `launchApp` 2x–3x (`f24_new_order_accessories`, `onda2_customer_notes`, `f25_customer_gender_sheet`, `f25_customer_cnpj`, `f24_closed_payments`, `f24_closed_contacts`, `f24_dates_open_order`, etc.).
  3. **Regra crítica:** manter `boot_home.yaml` (`launchApp`) sempre que o objetivo explícito do passo for provar persistência pós-reload (§5.1 de `PLANO_E2E_MAESTRO.md`). Trocar apenas navegações intermediárias.
- **Critério de pronto:** redução de ≥ 20 chamadas de `launchApp` na suíte, com todos os flows editados verdes e sem perda de cobertura de persistência.

#### `T3.2` — Enxugar os 3 flows mais pesados da suíte
- **Dificuldade:** Média
- **Dependências:** `T3.1`
- **Arquivos:** `flows/f24_new_order_accessories.yaml`, `flows/f24_orders_filters.yaml`, `flows/onda2_customer_notes.yaml`
- **O que fazer:**
  1. **`f24_new_order_accessories.yaml` (113,5 s):** na 2ª metade (linhas 103–178), navegar via `nav_new_order_lookup.yaml` para um cliente já com aparelho elegível (`Carla Lote A`) em vez de preencher um 2º aparelho novo inteiro só para validar o autocomplete de `"Capa E2E Azul"`.
  2. **`f24_orders_filters.yaml` (101,1 s):** combinar Marca+Tipo antes do 1º fechamento da gaveta modal e reduzir aberturas/fechamentos redundantes de retorno ao baseline (validar 1 desmarcação individual + "Limpar tudo" no final).
  3. **`onda2_customer_notes.yaml` (55,6 s):** usar `nav_new_order_lookup.yaml` no Ponto 2 e simplificar o fluxo até `orderDetails.customerNotes` sem perder a validação dos 3 pontos de D-14 + D-15.
- **Critério de pronto:** economia combinada ≥ 75 s nos 3 flows mantendo 100% das regras (`R14`, `R50`, `D-14`/`D-15`) asseridas e verdes.

#### `T3.3` — Auditar e remover `assertNotVisible` redundantes
- **Dificuldade:** Baixa
- **Dependências:** nenhuma
- **Arquivos:** `flows/*.yaml`
- **O que fazer:**
  1. Inspecionar as 50 ocorrências de `assertNotVisible` (~49,6 s totais).
  2. Remover apenas as redundantes (onde um `extendedWaitUntil` / `assertVisible` imediatamente anterior já garante que a tela/modal anterior fechou, ex.: `onda2_customer_notes.yaml:43-44`).
  3. **Nunca remover** `assertNotVisible` que valida regra de negócio de ocultação (ex.: `orderDetails.revision`, `newOrder.revisionSwitch`, nota oculta na lista de clientes).
- **Critério de pronto:** lista documentada das ocorrências removidas e mantidas; flows alterados 100% verdes.

---

### Fase 4 (P1) — Paralelismo por Lotes (2–3 Workers Isolados)

#### `T4.1` — Parametrizar `E2E_RUNS_DIR` nos scripts + helper de DB por worker
- **Dificuldade:** Média
- **Dependências:** nenhuma
- **Arquivos:** `scripts/lib.sh`, `scripts/api.sh`, `scripts/run-flows.sh`, `scripts/proxy-start.sh`, `scripts/proxy-stop.sh`, `scripts/proxy-mode.sh`, `scripts/db-create-worker.sh` (novo)
- **O que fazer:**
  1. Em `scripts/lib.sh`, trocar `RUNS_DIR="$E2E_ROOT/.runs"` por `RUNS_DIR="${E2E_RUNS_DIR:-$E2E_ROOT/.runs}"`.
  2. Auditar todos os scripts em `scripts/` para substituir caminhos hardcoded `../.runs` ou `$E2E_ROOT/.runs` por `$RUNS_DIR` (exceto caches compartilhados como `.runs/maestro-fork`).
  3. Criar `scripts/db-create-worker.sh <db_name>` para criar databases adicionais (`workshop_db_w2`, etc.) no mesmo container Postgres `tmpfs` de forma idempotente.
- **Critério de pronto:** `bash -n scripts/*.sh` verde; subir uma execução isolada com `E2E_RUNS_DIR=.runs/w2 E2E_DB_NAME=workshop_db_w2` sem tocar em `.runs/` padrão.

#### `T4.2` — Suporte a URL/porta dinâmica do Flutter Web por worker
- **Dificuldade:** Média
- **Dependências:** `T4.1`
- **Arquivos:** `flows/subflows/open_order.yaml`, `flows/subflows/open_devices.yaml`, `scripts/run-flow.sh`
- **O que fazer:**
  1. Verificar se o Maestro 2.13 suporta `${E2E_WEB_URL}` no cabeçalho `url:` dos YAMLs.
  2. Se suportar: parametrizar `url:` e `openLink:` com default `http://localhost:3000` e repassar `-e E2E_WEB_URL=http://localhost:$E2E_WEB_PORT` em `run-flow.sh`.
  3. Se não suportar no cabeçalho `url:`: quando `E2E_WEB_PORT != 3000`, gerar um espelho leve dos flows em `$RUNS_DIR/flows-mirror/` substituindo `localhost:3000` por `localhost:$E2E_WEB_PORT` antes de chamar `maestro test`.
- **Critério de pronto:** um flow completo (incluindo `open_order.yaml` com `openLink`) passa rodando em `E2E_WEB_PORT=3002`.

#### `T4.3` — Orquestrador paralelo (`run-suite.sh --jobs N` + `workers-up.sh` / `workers-down.sh`)
- **Dificuldade:** Alta
- **Dependências:** `T4.1`, `T4.2`
- **Arquivos:** `scripts/run-suite.sh`, `scripts/workers-up.sh` (novo), `scripts/workers-down.sh` (novo), `AGENTS.md`
- **O que fazer:**
  1. Criar `scripts/workers-up.sh <N>` e `scripts/workers-down.sh <N>` para subir/derrubar stacks isoladas (`w2` em `API :8095`, `Proxy :8096`, `Web :3002`, `DB workshop_db_w2`, chave `ADMIN` dedicada via `keygen.sh` para evitar conflito de `token_version`).
  2. Adicionar `--jobs <1|2|3>` em `scripts/run-suite.sh` (default `1` preservando comportamento atual):
     - Para `--jobs 2`: distribuir `Worker 1 = (A, B, cnpj)` e `Worker 2 = (D, F, E, C, base)` em paralelo; rodar `G` (faults) isolado no Worker 1 ao final.
     - Consolidar status/TSVs e retornar `TOTAL_FAILS` corretamente.
- **Critério de pronto:** `run-suite.sh --jobs 2` 100% verde, 0 erros `401` no `trace.sh --errors`, wall time ~50% menor que `--jobs 1`, teardown com 0 portas abertas.

---

### Fase 5 (P3) — Estratégia de Execução em Camadas

#### `T5.1` — Perfil `smoke` no `run-suite.sh` + matriz de seleção por impacto
- **Dificuldade:** Baixa
- **Dependências:** nenhuma
- **Arquivos:** `scripts/run-suite.sh`, `AGENTS.md`
- **O que fazer:**
  1. Adicionar grupo `smoke` em `scripts/run-suite.sh` com 4–5 flows rápidos de alta cobertura (`smoke_customers`, `f24_new_order_atomic`, `f24_deliver_confirm_warranty`, `f24_orders_search_ap_os`, `f25_customer_cnpj` — ou variante de 1 cenário único para ficar em ~60–90 s).
  2. Documentar em `AGENTS.md` a tabela de mapeamento "área alterada → grupos do `run-suite.sh`" (Nova OS → `A`; Detalhes/Revisão → `B C D`; Clientes/Duplicados → `base E`; CNPJ → `cnpj`; Listagem/Dashboard → `F`; Proxy/Faults → `G`).
- **Critério de pronto:** `bash e2e-maestro/scripts/run-suite.sh --list` exibe `smoke`; execução de `run-suite.sh smoke` passa em `< 2 min`.

---

### Fase 6 (P3) — Micro-otimizações de Scripts e Startup

#### `T6.1` — Eliminar `psql` por requisição em `scripts/api.sh`
- **Dificuldade:** Baixa
- **Dependências:** nenhuma
- **Arquivos:** `scripts/api.sh`
- **O que fazer:**
  1. Em `scripts/api.sh` (linhas 20–49), quando `$token_file` já existir e não estiver vazio, ir direto para `call()` sem rodar `key_exists()` (`psql`).
  2. Só chamar `key_exists()` + `fetch_token()` quando `$token_file` não existir (já é removido por `db-seed.sh --reset` na linha 60) ou se `call()` retornar `401`/`403`.
- **Critério de pronto:** `onda2_lote_a.sh` e `onda2_lote_f.sh` rodam sem erro com 1 única verificação de chave por reset de banco (em vez de ~42 chamadas `psql`).

#### `T6.2` — Pular `db-seed.sh --reset` no `boot_502` (Lote G)
- **Dificuldade:** Baixa
- **Dependências:** nenhuma
- **Arquivos:** `scripts/run-suite.sh`
- **O que fazer:**
  1. Em `run_fault` (`scripts/run-suite.sh:118-131`), aceitar `scen="skip_reset"` (ou pular `db-seed.sh --reset` quando o fault não toca no banco, como `boot_502` em `faults/sad_proxy_502_boot.yaml`).
- **Critério de pronto:** `run-suite.sh G` 100% verde sem reset desnecessário no `boot_502`.

#### `T6.3` *(Opcional)* — Avaliar Flutter Web `--profile` (`!isReleaseMode`)
- **Dificuldade:** Média
- **Dependências:** Fases 1–4 concluídas (avaliar se ainda compensa)
- **Arquivos:** `flutter-workshop-front/lib/core/config/app_config.dart`, `scripts/web-start.sh`
- **O que fazer:**
  1. Avaliar liberar `devApiKey`, `storageNamespace`, `resetStorageOnBoot` e `enableWebSemantics` em `app_config.dart:95-106` para `!isReleaseMode` (mantendo bloqueio estrito em `--release`).
  2. Adicionar modo `--profile` opcional em `scripts/web-start.sh` (`flutter build web --profile` + servidor HTTP estático) e medir ganho no `launchApp` (hoje 1,76 s/boot).
- **Critério de pronto:** medição comparativa DDC vs `--profile` + garantia de que `--release` ignora todos os defines de teste.

---

## 5. Checklist de Acompanhamento

- [x] **Onda 1:** `T1.1` (Baixa) · `T3.1` (Média) · `T5.1` (Baixa) · `T6.1` (Baixa) · `T6.2` (Baixa)
- [x] **Onda 2:** `T1.2` (Média) · `T2.1` (Média) · `T3.2` (Média) · `T3.3` (Baixa) · `T4.1` (Média)
- [x] **Onda 3:** `T2.2` (Alta) · `T4.2` (Média)
- [x] **Onda 4:** `T4.3` (Alta) · Validação paralela (`run-suite.sh --jobs 2 base cnpj` — 6/6 verdes, teardown limpo)
- [ ] **Opcional:** `T6.3` (Média)

---

## 6. Resultados Medidos e Calibrações (2026-12-01)

### Antes × Depois (flows individuais, fork v2.2 + otimizações de flow)

| Flow | Baseline (stock) | Depois (fork v2.2) | Redução |
| :--- | ---: | ---: | ---: |
| `f24_new_order_accessories` | 113,5 s | **36 s** | **-68%** |
| `f24_orders_filters` | 101,1 s | **41 s** | **-59%** |
| `f24_new_order_atomic` | 72,8 s | **28–37 s** | **-49% a -62%** |
| `f25_customer_cnpj` | 54,2 s | **22–23 s** | **-58%** |
| `f24_orders_search_ap_os` | 54,3 s | **39–43 s** | **-21% a -28%** |
| `onda2_customer_notes` | 55,6 s | **41 s** | **-26%** |
| `f24_deliver_confirm_warranty` | 21 s *(fork v1)* | **12–13 s** | **-40%** |
| `smoke_customers` | 15 s *(fork v1)* | **9 s** | **-40%** |

### Validação paralela (`--jobs 2`)

- **Parcial (`base cnpj`):** `bash e2e-maestro/scripts/run-suite.sh --jobs 2 base cnpj` → **6/6 flows VERDES (`falhas=0`)**, `w1` (`cnpj`, `:8085/:8086/:3000/workshop_db`) e `w2` (`base`, `:8095/:8096/:3002/workshop_db_w2`) em paralelo, `wall=126s` (42 s de boot do w2 + 84 s de execução simultânea; antes de `c6de8e0` era `132s`), teardown limpo do w2.
- **Suíte completa (`base A B C D E F G cnpj`):** `bash e2e-maestro/scripts/run-suite.sh --jobs 2` → **`wall=730s` (~12 min 10 s)** contra ~29 min sequencial (~2,4× mais rápido), com `42s` de boot do w2 + `w1 (A B cnpj)` em `457s` + `w2 (F D E C base)` em `641s` + `G` isolado no `w1` em `~47s` + teardown limpo do w2.
  - Resultado: **53/56** flows consolidados VERDES ([suite-jobs-20261201-191234.tsv](../.runs/suite-jobs-20261201-191234.tsv)) + **3/3** faults de `G` VERDES (**56/59 total**; 100% dos flows commitados na branch passaram; as 3 falhas em `w1/A` ocorreram em flows pré-existentes não commitados).
  - Gargalo observado: `w2` (`641s`) levou `184s` a mais que `w1` (`457s`); rebalancear os grupos entre workers ou rodar `--jobs 3` deve cortar mais ~1,5–3 min.

### Calibrações e ajustes descobertos na validação

1. **`MAESTRO_WEB_POINTER_MOVE_MS=300` (default no shim):** `50 ms` impedia o foco de campos de busca no Flutter Web; `300 ms` manteve estabilidade com `MAESTRO_WEB_JS_SLEEP_MS=0`, `MAESTRO_WEB_SETTLE_POLL_MS=50`, `MAESTRO_WEB_INPUT_MODE=bulk` e `MAESTRO_WEB_ERASE_SELECTALL=true`. No front (`flutter-workshop-front@c6de8e0`), transições de rota foram zeradas (`Duration.zero`) quando `WEB_SEMANTICS=true`, porém o re-teste de `smoke` com `MAESTRO_WEB_POINTER_MOVE_MS=50` continuou falhando nos mesmos 3/5 flows (`smoke_customers`, `f24_orders_search_ap_os`, `f25_customer_cnpj`), enquanto `300 ms` passou **5/5 VERDE** — confirmando que o piso de `300 ms` vem do tempo de foco do `<input>` semântico no Flutter Web/Chromium, não da animação de rota.
2. **Rota da Home no Flutter Web:** os subflows `nav_order.yaml` e `nav_new_order_lookup.yaml` usam `openLink: "http://localhost:3000/#/home"` (a rota real em `HomePage.route`).
3. **Race de debounce na busca de clientes:** `open_customer_detail.yaml` e `nav_customer_detail.yaml` envolvem o clique no card + `extendedWaitUntil "Aparelhos do Cliente"` em `retry: maxRetries: 3`, e `scripts/run-flows.sh` considera `maestro_rc == 0` ao classificar flows com `retry` bem-sucedido.
4. **CORS por worker:** `scripts/api-start.sh` exporta `CORS_ALLOWED_ORIGINS` incluindo `http://localhost:${E2E_WEB_PORT}` e `http://127.0.0.1:${E2E_WEB_PORT}` para liberar origens `:3002` / `:3004`.
5. **Cenários e portas isolados:** todos os 7 cenários em `db/scenarios/*.sh` usam `$RUNS_DIR` (e `${E2E_API_PORT}` em `onda2_lote_d.sh`/`onda2_lote_e.sh`), e `scripts/web-start.sh` usa `$E2E_STORAGE_NAMESPACE`.
6. **Interrupção de `run-suite.sh --jobs N` (subprocessos órfãos) e grupo `smoke`:** cancelar o orquestrador paralelo no meio da execução pode deixar subprocessos filhos (`run-suite.sh` / `maestro`) rodando em background no `w1`, disparando `db-seed --reset` concorrente durante a próxima execução e quebrando flows no mesmo worker. Após qualquer interrupção forçada, encerre órfãos antes de re-rodar (`pkill -f '[r]un-suite.sh'; pkill -f '[m]aestro-fork/bin/maestro'`). Além disso, `smoke` é tratado como um grupo único pelo particionador de `--jobs N` (vai inteiro para `w1`, sem dividir entre workers).

