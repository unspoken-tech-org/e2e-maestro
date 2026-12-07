# Guia do Maestro + Flutter Web

Este guia documenta como operar o Maestro CLI e o `maestro mcp` especificamente contra o `flutter-workshop-front` rodando em Flutter Web (`http://localhost:3000`).

---

## 1. Instalação e Ferramentas

- Binário instalado em `~/.maestro/bin/maestro` (garanta `PATH="$HOME/.maestro/bin:$PATH"`).
- Verificar versão:
  ```bash
  PATH="$HOME/.maestro/bin:$PATH" maestro --version
  ```
- Rodar um flow em modo headless + `--no-ansi` (preferir o wrapper `run-flow.sh`, que reduz o stdout em ~99% e aplica o viewport base `E2E_VIEWPORT=1920x1400`):
  ```bash
  bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/smoke_customers.yaml
  ```
- Alterar o viewport on-the-fly por execução (aceita `{Width}x{Height}` ou presets `tall`=`1920x1400`, `fhd`=`1920x1080`, `desktop`=`1440x900`, `tablet`=`768x1024`, `mobile`=`390x844`; precedência: `--viewport`/`--screen-size` > `E2E_VIEWPORT` env > `.env` > `1920x1400`):
  ```bash
  bash e2e-maestro/scripts/run-flow.sh --viewport mobile e2e-maestro/flows/smoke_customers.yaml
  bash e2e-maestro/scripts/run-flow.sh --viewport 1280x800 e2e-maestro/flows/smoke_customers.yaml
  E2E_VIEWPORT=tablet bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/
  ```
  - Para abrir o browser visível (diagnóstico visual), passe `--headed`.
  - **Nota do Maestro Web (`2.13.0`):** o driver aplica `--window-size` na abertura do Chrome (`--headless --screen-size WxH`); não há comando YAML para redimensionar no meio de um mesmo flow. Para testar múltiplos breakpoints, execute o flow uma vez por `--viewport`.
- Rodar a suíte padrão da pasta (sequencial — `flows/config.yaml` filtra para os flows da raiz, ignorando `subflows/`, `faults/` e `auth/`):
  ```bash
  bash e2e-maestro/scripts/run-flow.sh e2e-maestro/flows/
  ```
- Flows com pré-condição específica (`faults/` com `proxy-mode.sh` ou `auth/` com `web-start.sh --no-dev-key`) rodam individualmente passando o caminho do arquivo.

---

## 2. Usando `maestro mcp`

O Maestro inclui um servidor MCP nativo (`maestro mcp --no-viewer`, transporte STDIO) com 10 ferramentas:
- **Exploração local:** `list_devices`, `inspect_screen`, `take_screenshot`, `run`, `cheat_sheet`, `open_maestro_viewer`
- **Cloud (não usado aqui):** `list_cloud_devices`, `run_on_cloud`, `get_cloud_run_status`, `describe_cloud_run`

Quando usar cada modo:
- **`maestro mcp`**: para inspecionar a árvore de acessibilidade (`inspect_screen`) de uma tela nova, testar um comando interativo (`run`) ou capturar um screenshot pontual de diagnóstico.
- **`maestro test --headless`**: para executar e validar flows YAML versionados em `e2e-maestro/flows/`.

---

## 3. Particularidades Críticas do Flutter Web no Maestro

### 3.1. `ensureSemantics()` habilitado no boot
O `flutter-workshop-front/lib/main.dart` chama `SemanticsBinding.instance.ensureSemantics()` quando `kIsWeb` e o build recebe `--dart-define=WEB_SEMANTICS=true` (o `AppConfig` aceita o define em `!kReleaseMode` — debug e profile — e ignora em `kReleaseMode`). Sem isso, o Flutter Web não materializa a árvore DOM de semântica até o primeiro clique de leitor de tela, deixando os seletores `id:` invisíveis.

O `scripts/web-start.sh` já passa o define. Fora do Maestro a semântica fica desligada de propósito: forçá-la no debug faz o `<input>` do DOM perder o foco quando um overlay de sugestões entra na árvore de semântica, o que atrapalha quem digita devagar. Para dirigir o app por `Semantics(identifier:)` em outra ferramenta, suba com `--dart-define=WEB_SEMANTICS=true`.

### 3.2. Mapeamento `Semantics(identifier:)` → `id:`
Todo controle interativo do front segue a convenção canônica de `Semantics(identifier:)` definida em [flutter-workshop-front/CONVENTIONS.md](../../flutter-workshop-front/CONVENTIONS.md) (`<page>.<element>`, opções `<page>.<element>.<chave>`, cards `<page>.card.<id>`). Para consultar identificadores já expostos pelo Flutter sem grepar o código manualmente, use `bash e2e-maestro/scripts/semantics-index.sh --filter <padrao>` (e `--check-flows` no `check-e2e.sh` valida todos os `id:` dos flows). No Maestro Web, esse identificador mapeia **1:1** para o seletor `id:`:

```yaml
- tapOn:
    id: "drawer.customers"
- tapOn:
    id: "customers.search"
- inputText: "Ana Beatriz"
```

### 3.3. Limitação descoberta em `<input>` (`TextFormField`)
No Flutter Web, o Maestro lê o atributo `aria-label` do `<input>` como `text` do elemento — **não** o `.value` atual do campo.
- Exemplo: na tela `CustomerDetailPage`, o campo `customerDetail.name` exibe `"Ana Beatriz Silva"` visualmente, mas na hierarquia do Maestro aparece com `id: "customerDetail.name", text: "Nome"`.
- **Como asserir corretamente:**
  - Valide textos em widgets fora de `<input>` (títulos, cards, chips, badges, dropdowns como `customerDetail.gender` com `text: ".*Feminino.*"`, snackbars, diálogos).
  - Para confirmar que uma edição em `<input>` foi persistida no backend, combine a confirmação visual (snackbar/navegação) com uma consulta rápida via `bash e2e-maestro/scripts/sql.sh "SELECT ..."`.

### 3.4. Timeouts em `extendedWaitUntil` (lint do `check-e2e.sh`)
O default da stack é `E2E_WEB_MODE=profile` (bundle compilado por SHA, boot rápido; `E2E_WEB_MODE=dev` é opt-out para DDC). O lint determinístico do `scripts/check-e2e.sh` impõe **`timeout <= 15000`** em todo `extendedWaitUntil` de flows normais — `timeout: 30000` só é permitido nas 3 exceções de boot/fault/auth (`subflows/boot_home.yaml`, `faults/sad_proxy_502_boot.yaml`, `auth/sad_auth_setup.yaml`). Em flows novos, use `subflows/boot_home.yaml` / `subflows/nav_*.yaml` e mantenha `timeout <= 15000`.

### 3.5. Cabeçalho de Flows Web e Subflows
- Todo flow principal Web começa com:
  ```yaml
  url: http://localhost:3000
  ---
  - launchApp
  ```
- Subflows em `e2e-maestro/flows/subflows/` também precisam do cabeçalho `url: http://localhost:3000` seguido de `---`, e são invocados com `- runFlow: subflows/<arquivo>.yaml`.

### 3.6. Atalhos `wa.me` no Flutter Web
O `url_launcher_web` abre `LaunchMode.externalApplication` com
`window.open(url, '')`, ou seja, na **mesma aba** do Chromium headless. Um flow
que toque no atalho de WhatsApp (`customerDetail.whatsapp.*` /
`orderDetails.whatsapp.*`) troca a página que o Maestro está inspecionando pelo
WhatsApp e perde o app. Valide a existência do atalho por `id:` e, para o modal
de contato, use "Adicionar Contato" (o registro assistido usa os mesmos padrões:
Mensagem, telefone principal e data atual). Exemplo: `f26_whatsapp_registro_assistido.yaml`.

### 3.7. `pointerMove` seletivo no `maestro-fork` (patch 04)

O driver Web do Maestro move o ponteiro antes de cada clique (`Duration.ofMillis(400)` no
upstream). Esse movimento não é decorativo: no Flutter Web o clique só **entrega o foco de texto**
se o `mousemove` vier antes. Medido nesta suíte: com um move de `50 ms`, `smoke_customers`,
`f24_orders_search_ap_os` e `f25_customer_cnpj` falham no foco do `<input>` de busca mesmo sem
animação de rota; com `300 ms` os 5/5 do `smoke` ficam verdes.

O patch `scripts/maestro-fork/04-selective-pointer-move.patch` para de pagar esse tempo em todo
tap. No modo seletivo (default) o driver faz **uma** avaliação JS por tap — `document.activeElement`
mais `document.elementFromPoint(x, y)` no alvo do clique — e decide:

| Situação | Move antes do clique |
| :--- | :--- |
| há um editável focado (`INPUT`, `TEXTAREA`, `SELECT`, `isContentEditable`), ou o clique cai nele/num wrapper dele | delay de foco (default `300 ms`) |
| qualquer outro alvo (card, chip, item de drawer, botão) | `0 ms` (move instantâneo) |
| a avaliação JS falhou | delay de foco (nunca arrisca o foco) |

Variáveis (todas repassadas pelo shim do `maestro-fork.sh`):

```bash
MAESTRO_WEB_POINTER_MOVE_MODE=selective  # default; "fixed" volta ao comportamento antigo
MAESTRO_WEB_POINTER_MOVE_INPUT_MS=300    # delay de foco do modo seletivo (default = MOVE_MS)
MAESTRO_WEB_POINTER_MOVE_MS=300          # delay fixo de todo tap no modo "fixed"
```

`MAESTRO_WEB_POINTER_MOVE_MODE=fixed` é a saída de emergência: se um flow novo revelar flake de
foco (`erro: no focused element` do `inputText`/`eraseText`, ou um campo que não recebe o texto),
rode com `fixed` para confirmar a causa antes de investigar o flow, e volte para `selective`
depois. O custo da decisão são ~20–40 ms por tap (um `Runtime.evaluate` avulso, o mesmo canal
cacheado do `executeJS`), contra os `300 ms` que ele evita em todo tap que não é de campo.

---

## 4. Depuração de Falhas (Triagem Enxuta: UI, Rede, Backend e Console)

Para economizar contexto, **evite ler crus** `maestro.log`, `commands.json`, `proxy-trace.jsonl` ou `api.log` inteiro (e nunca leia `web.log` para erro de teste — ele só tem saída de boot/DDC):

1. **Triagem em 1 chamada (`triage.sh`):**
   - Rode `bash e2e-maestro/scripts/triage.sh`: mostra o comando exato que falhou no Maestro, os erros HTTP (`>= 400`) com `rid=` (`X-Request-Id`) e `ProblemDetail`, e as linhas correspondentes do `api.log` já filtradas por `rid=` (com frames de framework colapsados).
2. **Árvore de elementos (Maestro):**
   - Se o erro for seletor/visibilidade na UI, abra o JSON indicado por `triage.sh` em `e2e-maestro/.runs/maestro-out/<timestamp>/<flow>/screen-hierarchy/` (campos `resource-id` e `text`).
3. **Requisições HTTP estilo DevTools Network (`trace.sh`) + `api-log.sh`:**
   - `bash e2e-maestro/scripts/trace.sh --errors` ou `--path /v1/customer --body --headers` (trunca bodies em 600 chars e omite headers boilerplate por padrão; use `--full-body` ou `--all-headers` só quando necessário).
   - Para aprofundar no backend de uma requisição específica: `bash e2e-maestro/scripts/api-log.sh --rid <prefixo>` (use `--raw` só se precisar do stacktrace de framework completo).
4. **Logs do app Flutter Web (`AppLogger` / `FlutterError` / console do navegador):**
   - O `flutter run -d web-server` (`.runs/web.log`) **não** captura o console do Chromium aberto pelo `maestro test --headless`.
   - Em `kDebugMode`, o front já espelha todo `AppLogger`, `debugPrint`, `FlutterError` completo (incluindo `RenderFlex overflow`) e `PlatformDispatcher.onError` para o `console` do navegador.
   - Quando precisar ler esses logs ou investigar erros nativos do browser (ex.: CORS, JS interop), abra `http://localhost:3000` numa sessão interativa via browser/CDP para reproduzir o passo e inspecionar o console diretamente.
