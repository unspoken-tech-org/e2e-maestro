# Quickstart — Stack E2E + Patrol

Esta stack fornece banco, S3 de fotos, API e proxy para os testes do Patrol em `flutter-workshop-front`. Os testes em si ficam em `flutter-workshop-front/patrol_test/` e são executados por `flutter-workshop-front/scripts/patrol/run.sh`.

---

## 1. Preparação

Clone `workshop_rest_api` e `flutter-workshop-front` ao lado de `workshop-e2e-stack`:

```text
workshop-fe-be/
├── workshop_rest_api/
├── flutter-workshop-front/
└── workshop-e2e-stack/
```

Crie o `.env` local (opcional; os defaults sintéticos estão em `.env.example`):

```bash
cp -n workshop-e2e-stack/.env.example workshop-e2e-stack/.env
```

---

## 2. Subir a stack

```bash
# 1. Postgres tmpfs + gateway S3 + bucket das fotos
bash workshop-e2e-stack/scripts/db-up.sh

# 2. API Spring Boot (Flyway aplica migrations). Use --ref para branch/tag/commit
bash workshop-e2e-stack/scripts/api-start.sh
# bash workshop-e2e-stack/scripts/api-start.sh --ref origin/feature/minha-branch

# 3. Dados base + (opcional) cenário
bash workshop-e2e-stack/scripts/db-seed.sh --reset
# bash workshop-e2e-stack/scripts/db-seed.sh --reset scenarios/pagination_customers.sql

# 4. Proxy de falhas (entre Flutter Web e API)
bash workshop-e2e-stack/scripts/proxy-start.sh

# 5. Diagnóstico read-only
bash workshop-e2e-stack/scripts/doctor.sh
# bash workshop-e2e-stack/scripts/doctor.sh --context-only
# bash workshop-e2e-stack/scripts/doctor.sh --backend-only
```

Ou, em um comando, use `stack-up.sh` (cria worktree isolada da ref da API, sobe DB+S3+API+proxy e grava `.runs/stack.env`):

```bash
bash workshop-e2e-stack/scripts/stack-up.sh --branch origin/feature/minha-branch --waha mock
# bash workshop-e2e-stack/scripts/stack-up.sh --dry-run --waha real --whatsapp-redirect-to 11987654321
```

---

## 3. Rodar o Patrol

O Patrol lê `E2E_DIR` para localizar esta stack e usa `scripts/patrol/run.sh <linux|web|all> [grupos...]`:

```bash
(cd flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux customers_base commercial_whatsapp)
# (cd flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh web customers_base)
```

Cada grupo reseta/seeda o banco via `db-seed.sh` + `db/scenarios/<cenario>.sh`, aplica `proxy-mode.sh pass` e roda os testes; o grupo `commercial_whatsapp` sobe o Fake WAHA com `waha-group.sh up` e desliga com `waha-group.sh down`.

### Patrol paralelo (`--jobs N`)

No Linux, `--jobs N` roda até N grupos de uma vez (N de 1 a 3; `--jobs=2` não é aceito; `web` e `all` não aceitam N > 1). O `--jobs` vem depois da plataforma e antes dos grupos; sem `--jobs`, nada muda:

```bash
(cd flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux --jobs 3)
# (cd flutter-workshop-front && E2E_DIR=../workshop-e2e-stack bash scripts/patrol/run.sh linux --jobs 2 auth photos)
```

Para a suíte completa, o recomendado é `--jobs 3`: cerca de 6 a 7 min com 3 workers, contra cerca de 16 min em série. Para um único grupo, use o modo serial: um grupo nunca é dividido entre workers.

Requisitos:

- Só o `db-up.sh` precisa estar no ar. Cada worker cria a própria API, proxy, banco, bucket e KWin; a stack que já está aberta não é usada nem alterada.
- 3 GB de memória disponível por worker; `PATROL_SKIP_MEMORY_CHECK=1` pula a checagem.
- Uma execução paralela por usuário por vez; a segunda sai com status 2.
- A API testada é `API_DIR`, senão o checkout que a stack aberta está rodando, senão o padrão da stack. Ela é impressa no início da execução: confira.

Logs e status:

- Logs em `flutter-workshop-front/build/patrol/w<k>/`, apagados no início do próximo `--jobs`. Logs do modo serial ficam em `build/patrol/`.
- Status de saída: 0 se todos passaram, 1 se algum teste falhou, 2 se algo não pôde rodar; 2 prevalece sobre 1. Interrompido: 130 (Ctrl+C) ou 143 (SIGTERM); SIGHUP retorna 129.

Limpeza e recuperação:

- Ctrl+C limpa sozinho. Depois de um `kill -9`, o próximo `--jobs` limpa. Se não for possível (por exemplo, o checkout da stack foi apagado), o `worker.sh up` recusa o banco de outro dono e imprime como removê-lo.
- As cópias em `~/.cache/workshop-patrol/workers` ocupam cerca de 5 GB e podem ser apagadas quando nenhuma execução paralela estiver em andamento; a próxima execução fica mais lenta.
- Para uso manual, `bash workshop-e2e-stack/scripts/worker.sh up <k>` e `down <k>` (k de 1 a 3) sobem/derrubam a stack isolada do worker `<k>` (exige `db-up.sh` no ar e `API_DIR` válido), com banco `workshop_db_w<k>`, bucket `e2e-photos-patrol-w<k>` e estado em `.runs/workers/w<k>/`.

### Android local (AVD ou aparelho físico)

O `scripts/android-emu.sh` sobe/reutiliza um AVD local ou valida um aparelho físico, aplica `adb reverse` para o proxy (`8086`) e para o S3 (`7070`) e imprime `ANDROID_SERIAL=<serial>` em stdout (os logs vão para stderr) para o runner Android consumir.

```bash
# Emulador local (default Medium_Phone_API_36.1; override: E2E_ANDROID_AVD ou --avd)
bash workshop-e2e-stack/scripts/android-emu.sh up
# Aparelho físico conectado (precisa estar em state=device; nunca é iniciado/encerrado)
bash workshop-e2e-stack/scripts/android-emu.sh up --device <serial>
# Portas alternativas (defaults: proxy 8086, s3 7070)
bash workshop-e2e-stack/scripts/android-emu.sh up --proxy-port 8096 --s3-port 7090

# Status read-only (dispositivos + adb reverse --list)
bash workshop-e2e-stack/scripts/android-emu.sh status
# Evidência de falha: <out_dir>/logcat.txt e <out_dir>/screen.png (best-effort)
bash workshop-e2e-stack/scripts/android-emu.sh capture-failure <serial> <out_dir>
# Teardown: remove adb reverse e só encerra emulador iniciado por este script
bash workshop-e2e-stack/scripts/android-emu.sh down [--serial <serial>]
```

- O SDK é resolvido por `ANDROID_SDK_ROOT`/`ANDROID_HOME` (fallback `$HOME/Android/Sdk`), localizando `adb` e `emulator` mesmo fora do `PATH`.
- O AVD sobe headless (`-no-window -no-audio -no-boot-anim -gpu swiftshader_indirect -no-snapshot -camera-back virtualscene`), aguarda `sys.boot_completed=1` (timeout default 180s, override `E2E_ANDROID_BOOT_TIMEOUT`) e desabilita animações apenas no emulador gerenciado (`MANAGED_EMU=1`). O estado fica em `${E2E_RUNTIME_DIR:-/tmp/workshop-e2e-android}/state.env`.
- `--device <serial>` grava `MANAGED_EMU=0`: o `down` só remove `adb reverse`; nunca encerra o aparelho físico nem altera animações/settings.
- Leitura de etiqueta: `E2E_LABEL_SCAN_FIXTURE=<valor>` é repassada por `api-start.sh` como `APP_LABEL_SCAN_FAKE_FIXTURE`. O proxy de falhas repassa headers customizados intactos (incluindo `X-Workshop-Label-Fixture`, também permitido no preflight CORS), mas não injeta headers dinamicamente — a fixture vem do env no boot da API ou do header enviado pelo cliente.

---

## 4. Inspeção e teardown

```bash
# Tráfego HTTP do proxy e logs da API
bash workshop-e2e-stack/scripts/trace.sh --errors
bash workshop-e2e-stack/scripts/api-log.sh --errors

# Processos/containers da stack
bash workshop-e2e-stack/scripts/stack-procs.sh list

# Teardown completo (proxy, API, WAHA, DB/S3 e worktree temporária)
bash workshop-e2e-stack/scripts/stack-down.sh
```

Postgres e S3 são containers compartilhados pela stack normal e por todos os workers do `--jobs`. Durante uma execução paralela, não use `db-down.sh`, `stack-down.sh` nem `stack-procs.sh kill`. O que cada comando para:

| Comando | O que para |
| :--- | :--- |
| `db-down.sh` | Containers Postgres e S3 compartilhados (`docker compose ... down --volumes`); quebra a stack normal e qualquer `--jobs` em andamento. |
| `stack-down.sh` | Proxy, API, Fake/WAHA real e órfãos da stack normal (`stack-procs.sh kill --all`, que também mata proxies e Fake WAHAs dos workers), containers Postgres/S3 via `db-down.sh` e a worktree temporária. |
| `stack-procs.sh kill <alvo>` | `--all` e `db` param o container compartilhado do Postgres. `--all`, `proxy` e `waha` também matam proxies e Fake WAHAs dos workers deste checkout. |
| `api-stop.sh` | Só a API da stack atual (normal, ou worker `<k>` com o `worker.env` dele carregado). |
| `proxy-stop.sh` | Só o proxy da stack atual (normal, ou worker `<k>` com o `worker.env` dele carregado). |
| `worker.sh down <k>` | Processos do worker `<k>`, o banco `workshop_db_w<k>` (se for deste checkout) e o bucket `e2e-photos-patrol-w<k>`. Não afeta a stack normal nem os outros workers. |

Para parar só componentes que você subiu manualmente:

```bash
bash workshop-e2e-stack/scripts/proxy-stop.sh
bash workshop-e2e-stack/scripts/api-stop.sh
bash workshop-e2e-stack/scripts/waha-mock-stop.sh
bash workshop-e2e-stack/scripts/waha-real-stop.sh
bash workshop-e2e-stack/scripts/db-down.sh   # compartilhado por stack normal e workers; derruba tudo
```
