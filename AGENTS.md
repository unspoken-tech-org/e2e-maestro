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

## 2. Onde está cada procedimento

O guia de entrada fica curto de propósito: procedimento que cresce vira doc em `docs/`. Este arquivo não deve passar de 130 linhas.

| Precisa… | Leia |
| --- | --- |
| Subir a stack do zero (Postgres, API, seed, proxy, web, flows, teardown) | [docs/quickstart.md](docs/quickstart.md) |
| Rodar a suíte por grupos, `smoke`, ou em paralelo (workers isolados) | [docs/suite-paralela.md](docs/suite-paralela.md) e §4 |
| Banco, API por `--ref`/worktree/pasta, proxy de falhas, Flutter Web, `keygen.sh` | [docs/backend-setup.md](docs/backend-setup.md) |
| Massa de dados, Flyway em branches, ritual da tag de produção | [docs/data-strategy.md](docs/data-strategy.md) |
| Maestro CLI/MCP, `Semantics` no Flutter Web, depuração de flow | [docs/maestro-guide.md](docs/maestro-guide.md) |
| Desempenho da suíte e navegação intra-flow | [docs/performance-plan.md](docs/performance-plan.md) |
| Stack a partir de branches de feature, watchdog, processos | `scripts/stack-up.sh`, `stack-down.sh`, `stack-procs.sh`, `stack-watch.sh` |

---

## 3. Regras Obrigatórias para Agentes

1. **Execução SEQUENCIAL por stack com a chave padrão:** `AuthService.authenticate` incrementa `token_version` mesmo para chaves `ADMIN`. Não rode dois flows em paralelo **na mesma stack/database** usando `E2E_ADMIN_API_KEY`. Paralelismo só via workers isolados (`run-suite.sh --jobs N`, ver [docs/suite-paralela.md](docs/suite-paralela.md)): cada worker tem database própria, então `api_keys`/`token_version` não se cruzam. Para sessões paralelas na mesma stack, gere chaves dedicadas com `scripts/keygen.sh`.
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
     4. **Console do app Flutter Web:** só abra `http://localhost:3000` numa sessão separada via browser/CDP quando precisar de `AppLogger`, `FlutterError` ou erros nativos do browser (veja `docs/maestro-guide.md`).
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
