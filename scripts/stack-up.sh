#!/usr/bin/env bash
# Sobe a stack E2E completa (Postgres + API + proxy + Flutter Web) a partir de
# worktrees git isolados de branches/tags/commits do backend e do front, sem
# tocar na branch nem nos arquivos não commitados de API_DIR/FRONT_DIR.
#
# Uso:
#   bash e2e-maestro/scripts/stack-up.sh
#   bash e2e-maestro/scripts/stack-up.sh --branch feat/minha-feature
#   bash e2e-maestro/scripts/stack-up.sh --api-branch feat/back --front-branch feat/front
#   bash e2e-maestro/scripts/stack-up.sh --no-fetch --api-branch origin/main
#   bash e2e-maestro/scripts/stack-up.sh --jobs 2
#   bash e2e-maestro/scripts/stack-up.sh --waha mock
#   bash e2e-maestro/scripts/stack-up.sh --waha real \
#     --whatsapp-redirect-to 5511987654321
#   bash e2e-maestro/scripts/stack-up.sh --dry-run --waha real
#   bash e2e-maestro/scripts/stack-up.sh --waha mock --waha-status WORKING --watch
#   bash e2e-maestro/scripts/stack-up.sh --extra-origin http://localhost:5173
#   bash e2e-maestro/scripts/stack-up.sh --no-systemd
#
# Flags:
#   --branch <ref>        ref (branch/tag/commit) usada na API e no front
#   --api-branch <ref>    ref do workshop_rest_api (default origin/main)
#   --front-branch <ref>  ref do flutter-workshop-front (default origin/main)
#   --jobs <N>            sobe também os workers w2..wN (N = 1..6, default 1)
#   --waha <modo>         none|mock|real (default none): mock sobe o Fake WAHA
#                         local; real sobe o container WAHA em Docker. Nos dois
#                         casos liga WHATSAPP_PROVIDER=waha na API.
#   --whatsapp-redirect-to <numero>
#                         trava de dev: todo envio vai para este número de teste
#                         (vence a allowlist; default WHATSAPP_DEV_REDIRECT_TO)
#   --whatsapp-allowlist <csv>
#                         trava de dev: só entrega para estes números
#                         (default WHATSAPP_DEV_ALLOWLIST)
#   --waha-status <STATUS>
#                         com --waha mock, aplica POST /_mock/state {"status":...}
#                         logo após subir o mock (ex.: WORKING). Sem a flag o mock
#                         fica no estado inicial dele (sessão inexistente/STOPPED;
#                         default SCAN_QR_CODE ao iniciar a sessão)
#   --extra-origin <url>  origem extra no CORS_ALLOWED_ORIGINS da API (repetível;
#                         além da porta web e da 3000)
#   --watch               depois de subir, inicia o watchdog (stack-watch.sh) que
#                         reinicia db/Fake WAHA/API/proxy/web do Worker 1 que caírem
#   --dry-run             valida as flags e imprime a configuração, sem subir nada
#   --no-fetch            não roda `git fetch origin` nos repositórios base
#   --no-systemd          não relança em unidade systemd transitória (volta ao
#                         caminho antigo com setsid; equivalente a STACK_NO_SYSTEMD=1)
#   -h, --help            mostra esta ajuda
#
# Por padrão, quando há systemd de usuário, o script se relança em uma unidade
# transitória `stack-<slug>` (`systemd-run --user --remain-after-exit`) para que
# API/proxy/web/Fake WAHA/watchdog sobrevivam ao fim da sessão do chamador.
# Acompanhe com `systemctl --user status stack-<slug>` e derrube tudo com
# `stack-down.sh` (que para/reseta a unidade). Sem systemd, ou com --no-systemd,
# o comportamento antigo (setsid) é mantido.
#
# As worktrees ficam em .runs/worktrees/{api,front} (detached HEAD) e o estado
# da stack ativa em .runs/stack.env. Teardown: bash e2e-maestro/scripts/stack-down.sh
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"
# shellcheck source=scripts/stack-unit.sh
source "$(dirname "$0")/stack-unit.sh"

SCRIPTS="$E2E_ROOT/scripts"
STACK_RUNS_DIR="$E2E_ROOT/.runs"
STACK_STATE="$STACK_RUNS_DIR/stack.env"
WORKTREES_DIR="$STACK_RUNS_DIR/worktrees"
API_WT="$WORKTREES_DIR/api"
FRONT_WT="$WORKTREES_DIR/front"
DEFAULT_REF="origin/main"

# Argumentos originais e caminho absoluto do script: usados para se relançar
# dentro da unidade systemd com exatamente as mesmas flags (espaços preservados).
ORIG_ARGS=("$@")
SCRIPT_ABS="$(readlink -f "${BASH_SOURCE[0]}")"

# A stack canônica é sempre a do Worker 1 (`.runs`), mesmo que o chamador tenha
# exportado E2E_RUNS_DIR de outro worker: stack.env e worktrees têm endereço fixo.
export E2E_RUNS_DIR="$STACK_RUNS_DIR"
RUNS_DIR="$STACK_RUNS_DIR"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0" >&2
  exit 2
}

BRANCH_REF=""
API_REF=""
FRONT_REF=""
JOBS=1
DO_FETCH=1
DRY_RUN=0
WAHA_MODE="none"
WAHA_REDIRECT_TO="${WHATSAPP_DEV_REDIRECT_TO:-}"
WAHA_ALLOWLIST="${WHATSAPP_DEV_ALLOWLIST:-}"
WAHA_STATUS=""
EXTRA_ORIGINS=()
WATCH=0
NO_SYSTEMD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --branch)
      [[ $# -ge 2 ]] || { echo "[stack] --branch exige um valor (branch, tag ou commit)." >&2; exit 2; }
      BRANCH_REF="$2"
      shift 2
      ;;
    --api-branch)
      [[ $# -ge 2 ]] || { echo "[stack] --api-branch exige um valor (branch, tag ou commit)." >&2; exit 2; }
      API_REF="$2"
      shift 2
      ;;
    --front-branch)
      [[ $# -ge 2 ]] || { echo "[stack] --front-branch exige um valor (branch, tag ou commit)." >&2; exit 2; }
      FRONT_REF="$2"
      shift 2
      ;;
    --jobs)
      [[ $# -ge 2 ]] || { echo "[stack] --jobs exige um valor (1..6)." >&2; exit 2; }
      JOBS="$2"
      shift 2
      ;;
    --waha)
      [[ $# -ge 2 ]] || { echo "[stack] --waha exige um valor (none|mock|real)." >&2; exit 2; }
      WAHA_MODE="$2"
      shift 2
      ;;
    --whatsapp-redirect-to)
      [[ $# -ge 2 ]] || { echo "[stack] --whatsapp-redirect-to exige um número." >&2; exit 2; }
      WAHA_REDIRECT_TO="$2"
      shift 2
      ;;
    --whatsapp-allowlist)
      [[ $# -ge 2 ]] || { echo "[stack] --whatsapp-allowlist exige uma lista CSV de números." >&2; exit 2; }
      WAHA_ALLOWLIST="$2"
      shift 2
      ;;
    --waha-status)
      [[ $# -ge 2 ]] || { echo "[stack] --waha-status exige um status (ex.: WORKING)." >&2; exit 2; }
      WAHA_STATUS="$2"
      shift 2
      ;;
    --extra-origin)
      [[ $# -ge 2 ]] || { echo "[stack] --extra-origin exige uma URL (ex.: http://localhost:5173)." >&2; exit 2; }
      EXTRA_ORIGINS+=("$2")
      shift 2
      ;;
    --watch)
      WATCH=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --no-fetch)
      DO_FETCH=0
      shift
      ;;
    --no-systemd)
      NO_SYSTEMD=1
      shift
      ;;
    -h|--help) usage ;;
    *)
      echo "[stack] Flag desconhecida: $1" >&2
      usage
      ;;
  esac
done

if [[ ! "$JOBS" =~ ^[1-6]$ ]]; then
  echo "[stack] --jobs inválido: '$JOBS' (use 1..6)." >&2
  exit 2
fi

case "$WAHA_MODE" in
  none|mock|real) ;;
  *)
    echo "[stack] --waha inválido: '$WAHA_MODE' (use none, mock ou real)." >&2
    exit 2
    ;;
esac

if [[ -n "$WAHA_STATUS" ]]; then
  WAHA_STATUS="${WAHA_STATUS^^}"
  if [[ ! "$WAHA_STATUS" =~ ^[A-Z_]+$ ]]; then
    echo "[stack] --waha-status inválido: '$WAHA_STATUS' (ex.: WORKING, SCAN_QR_CODE, STOPPED)." >&2
    exit 2
  fi
  if [[ "$WAHA_MODE" != "mock" ]]; then
    echo "[stack] --waha-status só vale com --waha mock." >&2
    exit 2
  fi
fi

CORS_EXTRA=""
for _origin in "${EXTRA_ORIGINS[@]}"; do
  if [[ ! "$_origin" =~ ^https?://[^,[:space:]/]+$ ]]; then
    echo "[stack] --extra-origin inválida: '$_origin' (use esquema://host[:porta], sem barra final)." >&2
    exit 2
  fi
  CORS_EXTRA+="${CORS_EXTRA:+,}$_origin"
done
unset _origin

# Mesma normalização do WhatsAppPhoneNormalizer do backend: DDD + 8/9 dígitos
# (com ou sem 55). Validar aqui evita descobrir uma trava inválida só no boot.
canonical_whatsapp_digits() {
  local digits="$1"
  digits="${digits//[^0-9]/}"
  digits="${digits#"${digits%%[!0]*}"}"
  if [[ ${#digits} -eq 10 || ${#digits} -eq 11 ]]; then
    digits="55$digits"
  fi
  if [[ ${#digits} -eq 12 || ${#digits} -eq 13 ]] && [[ "$digits" == 55* ]]; then
    printf '%s\n' "$digits"
    return 0
  fi
  return 1
}

GUARD_REDIRECT=""
GUARD_ALLOWLIST=""
GUARD_ALLOWLIST_COUNT=0
if [[ -n "$WAHA_REDIRECT_TO" ]]; then
  if ! GUARD_REDIRECT="$(canonical_whatsapp_digits "$WAHA_REDIRECT_TO")"; then
    echo "[stack] ERRO: --whatsapp-redirect-to inválido: '$WAHA_REDIRECT_TO'." >&2
    echo "[stack]       Use DDD + 8/9 dígitos (ex.: 11987654321) ou 55 + número." >&2
    exit 2
  fi
fi
if [[ -n "$WAHA_ALLOWLIST" ]]; then
  IFS=',' read -r -a _allow_entries <<<"$WAHA_ALLOWLIST"
  for _entry in "${_allow_entries[@]}"; do
    _entry="${_entry#"${_entry%%[![:space:]]*}"}"
    _entry="${_entry%"${_entry##*[![:space:]]}"}"
    [[ -n "$_entry" ]] || continue
    if ! _canonical="$(canonical_whatsapp_digits "$_entry")"; then
      echo "[stack] ERRO: --whatsapp-allowlist tem número inválido: '$_entry'." >&2
      echo "[stack]       Use DDD + 8/9 dígitos (ex.: 11987654321) ou 55 + número." >&2
      exit 2
    fi
    if [[ -n "$GUARD_ALLOWLIST" ]]; then
      GUARD_ALLOWLIST+=","
    fi
    GUARD_ALLOWLIST+="$_canonical"
    GUARD_ALLOWLIST_COUNT=$((GUARD_ALLOWLIST_COUNT + 1))
  done
  unset _allow_entries _entry _canonical
  if (( GUARD_ALLOWLIST_COUNT == 0 )); then
    echo "[stack] ERRO: --whatsapp-allowlist vazia." >&2
    exit 2
  fi
fi

# Precedência: a flag específica vence; --branch preenche o lado que ficou vazio.
API_REF="${API_REF:-${BRANCH_REF:-$DEFAULT_REF}}"
FRONT_REF="${FRONT_REF:-${BRANCH_REF:-$DEFAULT_REF}}"

if (( DRY_RUN == 1 )); then
  echo "=== stack-up --dry-run (nada será iniciado) ==="
  printf '  %-26s %s\n' "API ref" "$API_REF"
  printf '  %-26s %s\n' "front ref" "$FRONT_REF"
  printf '  %-26s %s\n' "jobs" "$JOBS"
  printf '  %-26s %s\n' "WAHA_MODE" "$WAHA_MODE"
  if [[ "$WAHA_MODE" == "none" ]]; then
    printf '  %-26s %s\n' "WHATSAPP_PROVIDER" "noop (desligado)"
  else
    printf '  %-26s %s\n' "WHATSAPP_PROVIDER" "waha"
    printf '  %-26s %s\n' "WAHA_BASE_URL" "http://127.0.0.1:$E2E_WAHA_PORT"
    printf '  %-26s %s\n' "WAHA_SESSION" "$E2E_WAHA_SESSION"
  fi
  if [[ "$WAHA_MODE" == "real" ]]; then
    printf '  %-26s %s\n' "WAHA_CONTAINER" "$E2E_WAHA_CONTAINER"
    printf '  %-26s %s\n' "WAHA_IMAGE" "$E2E_WAHA_IMAGE"
    if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
      printf '  %-26s %s\n' "docker" "disponível"
    else
      printf '  %-26s %s\n' "docker" "INDISPONÍVEL (necessário para --waha real)"
    fi
  fi
  printf '  %-26s %s\n' "WAHA status inicial" "${WAHA_STATUS:--}"
  printf '  %-26s %s\n' "CORS extra" "${CORS_EXTRA:--}"
  printf '  %-26s %s\n' "watchdog" "$( ((WATCH == 1)) && echo ligado || echo desligado)"
  if (( NO_SYSTEMD == 0 )) && [[ "${STACK_NO_SYSTEMD:-0}" != "1" ]] && stack_systemd_available; then
    printf '  %-26s %s\n' "unidade systemd" "$(stack_unit_name "$API_REF" "$FRONT_REF")"
  else
    printf '  %-26s %s\n' "unidade systemd" "desligada (caminho setsid)"
  fi
  printf '  %-26s %s\n' "WHATSAPP_DEV_REDIRECT_TO" "${GUARD_REDIRECT:--}"
  printf '  %-26s %s\n' "WHATSAPP_DEV_ALLOWLIST" "${GUARD_ALLOWLIST:--}"
  if [[ -n "$GUARD_REDIRECT" ]]; then
    printf '  %-26s %s\n' "trava de dev" "redirect (todo envio vai para $GUARD_REDIRECT)"
  elif [[ -n "$GUARD_ALLOWLIST" ]]; then
    printf '  %-26s %s\n' "trava de dev" "allowlist ($GUARD_ALLOWLIST_COUNT número(s))"
  else
    printf '  %-26s %s\n' "trava de dev" "NENHUMA"
  fi
  if [[ "$WAHA_MODE" == "real" && -z "$GUARD_REDIRECT" && -z "$GUARD_ALLOWLIST" ]]; then
    echo "  AVISO: --waha real sem trava de dev pode enviar mensagens a clientes reais." >&2
  fi
  exit 0
fi

# Quando há systemd de usuário, o stack-up se relança numa unidade transitória
# `stack-<slug>`: setsid sozinho não tira os processos do cgroup da sessão do
# chamador, então eles morreriam junto. --remain-after-exit mantém a unidade
# ativa (e os filhos vivos) depois que este script termina.
STACK_UNIT=""
JOURNAL_PID=""
JOURNAL_READER_PID=""
JOURNAL_DIR=""
JOURNAL_FIFO=""
JOURNAL_CURSOR_FILE=""
# Binário do journalctl; variável de teste permite simular falha imediata.
STACK_JOURNALCTL_BIN="${STACK_JOURNALCTL_BIN:-journalctl}"

# Cursor do journal antes do start: garante que só a saída desta execução seja
# transmitida, sem repetir logs de execuções anteriores da unidade.
journal_cursor_now() {
  "$STACK_JOURNALCTL_BIN" --user --no-pager -n 0 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' || true
}

# Lê o follow do journal por stdin e guarda o cursor final (impresso pelo
# journalctl com --show-cursor ao receber SIGTERM), sem mostrá-lo ao usuário.
journal_follow_reader() {
  local cursor_file="$1" line
  while IFS= read -r line; do
    case "$line" in
      "-- cursor: "*) printf '%s\n' "${line#-- cursor: }" >"$cursor_file" ;;
      *) printf '%s\n' "$line" ;;
    esac
  done
}

start_journal_follow() {
  local unit="$1" cursor="$2" keep_fd rfd
  local -a follow_args=(--user -u "$unit" -f -o cat --no-pager --show-cursor)

  JOURNAL_DIR="$(mktemp -d "$RUNS_DIR/.stack-journal.XXXXXX")"
  JOURNAL_FIFO="$JOURNAL_DIR/follow.fifo"
  JOURNAL_CURSOR_FILE="$JOURNAL_DIR/cursor"
  # Qualquer saída (set -e, sinais, erro no meio) remove o diretório temporário.
  trap 'cleanup_journal_tmp' EXIT
  mkfifo "$JOURNAL_FIFO"
  # keep_fd mantém as duas pontas do FIFO abertas enquanto os filhos abrem as
  # suas. O pai abre a ponta de leitura ANTES de soltar keep_fd: com um escritor
  # aberto o open não bloqueia, e o reader já nasce com o fd pronto. Assim um
  # journalctl que falhe antes de abrir o FIFO não deixa o reader preso no open
  # (era o deadlock do `wait` no stop_journal_follow/trap TERM).
  exec {keep_fd}<>"$JOURNAL_FIFO"
  exec {rfd}<"$JOURNAL_FIFO"
  # O reader herda só a ponta de leitura: sem fechar keep_fd nele, ele mesmo
  # seguraria um escritor aberto e nunca veria EOF quando o journalctl saísse.
  journal_follow_reader "$JOURNAL_CURSOR_FILE" <&"$rfd" {keep_fd}>&- &
  JOURNAL_READER_PID=$!
  exec {rfd}<&-

  if [[ -n "$cursor" ]]; then
    follow_args+=(--after-cursor="$cursor")
  fi
  "$STACK_JOURNALCTL_BIN" "${follow_args[@]}" >"$JOURNAL_FIFO" 2>/dev/null {keep_fd}>&- &
  JOURNAL_PID=$!
  exec {keep_fd}>&-
}

# `true` enquanto o processo existe e não é zumbi: kill -0 sozinho considera
# zumbis vivos até o wait, o que faria a espera abaixo gastar o teto à toa.
pid_alive() {
  local pid="$1" stat
  kill -0 "$pid" 2>/dev/null || return 1
  stat="$(ps -o stat= -p "$pid" 2>/dev/null || true)"
  [[ -n "$stat" && "${stat:0:1}" != "Z" ]]
}

# Espera um filho por até N ticks de 50 ms; se ele não sair, mata com KILL.
# Evita que journalctl/reader travados bloqueiem o teardown (inclusive no trap).
wait_pid_or_kill() {
  local pid="$1" ticks="${2:-40}"
  while (( ticks-- > 0 )) && pid_alive "$pid"; do
    sleep 0.05
  done
  if pid_alive "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

# Encerra o follow de forma graciosa: SIGTERM faz o journalctl imprimir o
# cursor final, e o reader repassa as linhas pendentes antes de sair.
stop_journal_follow() {
  local pid="${JOURNAL_PID:-}" reader="${JOURNAL_READER_PID:-}"
  if [[ -n "$pid" ]] && pid_alive "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  if [[ -n "$pid" ]]; then
    wait_pid_or_kill "$pid" 40
  fi
  if [[ -n "$reader" ]]; then
    # journalctl já morreu e keep_fd está fechado: o reader recebe EOF. O teto
    # cobre um writer inesperado e impede qualquer deadlock no trap TERM/INT.
    wait_pid_or_kill "$reader" 20
  fi
  JOURNAL_PID=""
  JOURNAL_READER_PID=""
}

journal_follow_cursor() {
  [[ -n "${JOURNAL_CURSOR_FILE:-}" && -f "$JOURNAL_CURSOR_FILE" ]] || return 0
  sed -n '1p' "$JOURNAL_CURSOR_FILE"
}

# Emite, sem -f, o que ficou depois do último cursor já transmitido.
print_journal_remainder() {
  local unit="$1" cursor="$2"
  [[ -n "$cursor" ]] || return 0
  "$STACK_JOURNALCTL_BIN" --user -u "$unit" --after-cursor="$cursor" --no-pager -o cat 2>/dev/null || true
}

cleanup_journal_tmp() {
  [[ -n "${JOURNAL_DIR:-}" ]] || return 0
  rm -rf "$JOURNAL_DIR"
  JOURNAL_DIR=""
  JOURNAL_FIFO=""
  JOURNAL_CURSOR_FILE=""
}

# SIGINT (Ctrl-C) é o único sinal que cancela a subida e para a unidade.
stack_interrupt() {
  echo
  echo "[stack] SIGINT recebido; parando a unidade ${STACK_UNIT}..." >&2
  stop_journal_follow
  systemctl --user stop "$STACK_UNIT" >/dev/null 2>&1 || true
  cleanup_journal_tmp
  echo "[stack] unidade ${STACK_UNIT} parada (ou já inativa)." >&2
  echo "[stack] dica: rode 'bash $SCRIPTS/stack-down.sh' para limpar container Postgres e worktrees restantes." >&2
  exit 130
}

# SIGTERM/SIGHUP vêm do fim da sessão, timeout de ferramenta ou kill do job.
# Nesse caso o chamador está indo embora, mas a unidade deve continuar.
stack_detach() {
  local signal="$1" rc="$2"
  echo
  echo "[stack] $signal recebido; mantendo a unidade ${STACK_UNIT} em segundo plano." >&2
  stop_journal_follow
  cleanup_journal_tmp
  echo "[stack] a stack continua subindo, independente desta sessão." >&2
  echo "[stack] acompanhe: systemctl --user status $STACK_UNIT" >&2
  echo "[stack]             journalctl --user -u $STACK_UNIT -f" >&2
  echo "[stack] derrube com: bash $SCRIPTS/stack-down.sh" >&2
  exit "$rc"
}

warn_if_linger_disabled() {
  local linger user
  user="${USER:-$(id -un)}"
  linger="$(stack_linger_state || true)"
  [[ "$linger" == "no" ]] || return 0
  echo "[stack] AVISO: linger desativado para $user: sem sessão de login ativa, o systemd de usuário encerra a unidade." >&2
  echo "[stack]        Para a stack sobreviver ao fim da última sessão (SSH/headless): loginctl enable-linger $user" >&2
}

run_in_stack_unit() {
  local unit="$1" cursor state substate load_state code status rc follow_cursor
  local inactive_ticks=0
  local env_file marker_before_exists=0 marker_before="" marker_changed=0
  local run_rc=0 env_file_consumed=0
  local -a systemd_run_args=() inner_args=()

  if stack_systemd_type_exec_supported; then
    env_file_consumed=1
  fi

  # Marcador e envfile podem já ser de outra execução concorrente com o mesmo
  # slug: grave/remova apenas o que esta execução criou ou alterou.
  if [[ -e "$STACK_UNIT_MARKER" ]]; then
    marker_before_exists=1
    marker_before="$(cat "$STACK_UNIT_MARKER" 2>/dev/null || true)"
  fi
  if [[ "$(stack_unit_marker_read 2>/dev/null || true)" != "$unit" ]]; then
    if (( marker_before_exists == 1 )); then
      # Substitui o marcador de uma unidade anterior já parada/resetada; pode
      # ser restaurado ao conteúdo capturado se o start falhar.
      marker_changed=1
      if ! stack_unit_marker_write "$unit"; then
        echo "[stack] ERRO: não foi possível gravar $STACK_UNIT_MARKER (marcador da unidade)." >&2
        return 1
      fi
    elif stack_unit_marker_create "$unit"; then
      marker_changed=1
    elif [[ "$(stack_unit_marker_read 2>/dev/null || true)" != "$unit" ]]; then
      # Outra execução criou o marcador primeiro, para outra unidade: não
      # assuma a posse nem continue misturando estados.
      echo "[stack] ERRO: outra execução gravou $STACK_UNIT_MARKER para outra unidade." >&2
      return 1
    fi
  fi

  if ! env_file="$(stack_unit_env_file_new)"; then
    echo "[stack] ERRO: não foi possível criar o envfile da unidade em $(dirname "$STACK_UNIT_ENV_FILE")." >&2
    stack_unit_marker_rollback "$marker_changed" "$marker_before_exists" "$marker_before"
    return 1
  fi
  STACK_UNIT_ENV_FILE="$env_file"
  # O envfile com segredos já está (ou vai estar) no disco: qualquer sinal
  # durante a gravação e o start precisa apagá-lo antes de sair. Com Type=exec o
  # systemd lê o arquivo antes do exec e ele pode ir embora; sem Type=exec
  # (systemd antigo) ele fica para o stack-down.
  trap 'if (( env_file_consumed == 1 )); then stack_unit_env_file_remove "$STACK_UNIT_ENV_FILE"; fi; systemctl --user stop "$STACK_UNIT" >/dev/null 2>&1 || true; exit 130' INT
  trap 'if (( env_file_consumed == 1 )); then stack_unit_env_file_remove "$STACK_UNIT_ENV_FILE"; fi; exit 143' TERM
  trap 'if (( env_file_consumed == 1 )); then stack_unit_env_file_remove "$STACK_UNIT_ENV_FILE"; fi; exit 129' HUP

  if ! stack_unit_env_file_write "$env_file"; then
    echo "[stack] ERRO: não foi possível gravar $env_file (ambiente da unidade)." >&2
    stack_unit_env_file_remove "$env_file"
    trap - INT TERM HUP
    stack_unit_marker_rollback "$marker_changed" "$marker_before_exists" "$marker_before"
    return 1
  fi

  cursor="$(journal_cursor_now)"

  echo "[stack] relançando em unidade systemd transitória: $unit"
  echo "[stack] (a stack sobrevive ao fim desta sessão; opt-out: --no-systemd ou STACK_NO_SYSTEMD=1)"
  warn_if_linger_disabled

  systemd_run_args=(
    --user --quiet --remain-after-exit --unit="$unit"
    --working-directory="$PWD"
    --property=TimeoutStopSec=15s
    --property="EnvironmentFile=$STACK_UNIT_ENV_FILE"
    --setenv="STACK_SYSTEMD_UNIT=$unit"
  )
  if (( env_file_consumed == 1 )); then
    # Type=exec: o start job só conclui depois do exec do script relançado, e o
    # systemd lê o EnvironmentFile antes disso. O envfile com segredos pode
    # sair do disco assim que o systemd-run retornar.
    systemd_run_args+=(--property=Type=exec)
  fi
  inner_args=("${ORIG_ARGS[@]}")
  if stack_systemd_expand_environment_supported; then
    systemd_run_args+=(--expand-environment=no)
  else
    # systemd < 254 não aceita --expand-environment=no: escapa `$` para que
    # argumentos com $VAR cheguem idênticos ao script relançado.
    local i
    for i in "${!inner_args[@]}"; do
      inner_args[i]="${inner_args[i]//\$/\$\$}"
    done
  fi

  # Enquanto o systemd-run corre, o envfile ainda existe; os traps instalados
  # junto com a criação do arquivo cobrem Ctrl-C/TERM/HUP nessa janela.

  systemd-run "${systemd_run_args[@]}" -- bash "$SCRIPT_ABS" "${inner_args[@]}" || run_rc=$?

  if (( env_file_consumed == 1 )); then
    stack_unit_env_file_remove "$STACK_UNIT_ENV_FILE"
  fi
  trap - INT TERM HUP

  if (( run_rc != 0 )); then
    echo "[stack] ERRO: systemd-run não conseguiu iniciar a unidade $unit." >&2
    stack_unit_env_file_remove "$STACK_UNIT_ENV_FILE"
    stack_unit_marker_rollback "$marker_changed" "$marker_before_exists" "$marker_before"
    return 1
  fi

  start_journal_follow "$unit" "$cursor"
  trap 'stack_interrupt' INT
  trap 'stack_detach SIGTERM 143' TERM
  trap 'stack_detach SIGHUP 129' HUP

  while :; do
    state="$(systemctl --user show -p ActiveState --value "$unit" 2>/dev/null || true)"
    substate="$(systemctl --user show -p SubState --value "$unit" 2>/dev/null || true)"
    load_state="$(systemctl --user show -p LoadState --value "$unit" 2>/dev/null || true)"
    case "$state" in
      active)
        if [[ "$substate" == "exited" ]]; then
          break
        fi
        ;;
      failed) break ;;
      inactive|"")
        # Unidade transitória parada sai do manager (LoadState=not-found). Se
        # ainda aparece como loaded, espera o estado final (failed) para não
        # ler ExecMainStatus zerado no meio da transição.
        if [[ "$load_state" != "loaded" ]]; then
          break
        fi
        inactive_ticks=$((inactive_ticks + 1))
        if (( inactive_ticks >= 5 )); then
          break
        fi
        ;;
    esac
    sleep 0.2
  done

  stop_journal_follow
  follow_cursor="$(journal_follow_cursor || true)"
  if [[ -z "$follow_cursor" ]]; then
    follow_cursor="$cursor"
  fi
  print_journal_remainder "$unit" "$follow_cursor"
  cleanup_journal_tmp
  trap - INT TERM HUP

  # `systemctl show` devolve ExecMainCode numérico (1=exited, 2=killed,
  # 3=dumped) e ExecMainStatus com o código de saída ou o número do sinal.
  code="$(systemctl --user show -p ExecMainCode --value "$unit" 2>/dev/null || true)"
  status="$(systemctl --user show -p ExecMainStatus --value "$unit" 2>/dev/null || true)"
  case "$code" in
    1) rc="${status:-1}" ;;
    2|3) rc=$((128 + ${status:-15})) ;;
    *) rc=1 ;;
  esac

  if (( rc != 0 )); then
    echo "[stack] stack-up falhou dentro da unidade $unit (exit=$rc)." >&2
    echo "[stack] se sobrar algo, limpe com: bash $SCRIPTS/stack-down.sh" >&2
  else
    echo "[stack] unidade $unit ativa (independente da sessão do chamador)."
  fi
  return "$rc"
}

stack_systemd_opted_out() {
  (( NO_SYSTEMD == 1 )) || [[ "${STACK_NO_SYSTEMD:-0}" == "1" ]]
}

# Recusa amigável quando já há stack na unidade; só failed/inactive pode ser
# parada/resetada. Cobre a segunda execução antes de write_state (cenário em
# que .runs/stack.env ainda não existe).
refuse_unit_in_use() {
  local unit="$1" state="$2" origin="${3:-mesma execução}"
  echo "[stack] ERRO: já existe uma stack em uso na unidade $unit (estado: $state; $origin)." >&2
  echo "[stack]       Acompanhe: systemctl --user status $unit" >&2
  echo "[stack]       Derrube antes de subir outra: bash $SCRIPTS/stack-down.sh" >&2
  exit 1
}

if [[ -z "${STACK_SYSTEMD_UNIT:-}" ]] && ! stack_systemd_opted_out && stack_systemd_available; then
  STACK_UNIT="$(stack_unit_name "$API_REF" "$FRONT_REF")"

  # Reexecução: mantém a recusa amigável do estado em vez de deixar o
  # systemd-run falhar com "unit already exists".
  if [[ -e "$STACK_STATE" ]]; then
    echo "[stack] ERRO: já existe uma stack registrada em $STACK_STATE." >&2
    echo "[stack]       Derrube a atual antes de subir outra: bash $SCRIPTS/stack-down.sh" >&2
    exit 1
  fi

  # Marcador de execução anterior: não sobrescrever se a unidade dela ainda
  # está subindo/ativa (pode ser outra stack que este chamador não conhece).
  previous_unit="$(stack_unit_marker_read || true)"
  if [[ -n "$previous_unit" && "$previous_unit" != "$STACK_UNIT" ]]; then
    previous_state="$(stack_unit_state "$previous_unit")"
    case "$previous_state" in
      active|activating|reloading|deactivating)
        refuse_unit_in_use "$previous_unit" "$previous_state" "marcador .runs/stack-unit.env"
        ;;
      failed|inactive)
        echo "[stack] unidade anterior $previous_unit está $previous_state; limpando antes de trocar o marcador..."
        systemctl --user stop "$previous_unit" >/dev/null 2>&1 || true
        systemctl --user reset-failed "$previous_unit" >/dev/null 2>&1 || true
        ;;
      ausente)
        ;;
      *)
        echo "[stack] AVISO: unidade anterior $previous_unit está em estado '$previous_state'; o marcador será substituído pela unidade $STACK_UNIT desta execução." >&2
        ;;
    esac
  fi

  # Mesmo nome: se estiver active/activating/reloading, há outra subida (ou
  # stack já no ar) antes de write_state; parar/resetar aqui mataria a outra.
  same_state="$(stack_unit_state "$STACK_UNIT")"
  case "$same_state" in
    active|activating|reloading|deactivating)
      refuse_unit_in_use "$STACK_UNIT" "$same_state" "mesmo nome de unidade"
      ;;
    failed|inactive)
      echo "[stack] unidade órfã $STACK_UNIT ($same_state); parando e resetando antes de recriar..."
      systemctl --user stop "$STACK_UNIT" >/dev/null 2>&1 || true
      systemctl --user reset-failed "$STACK_UNIT" >/dev/null 2>&1 || true
      ;;
    ausente) ;;
    *)
      echo "[stack] ERRO: unidade $STACK_UNIT em estado inesperado '$same_state'; não vou parar/resetar." >&2
      echo "[stack]       Confira com: systemctl --user status $STACK_UNIT" >&2
      exit 1
      ;;
  esac
  if stack_unit_known "$STACK_UNIT"; then
    echo "[stack] ERRO: não foi possível liberar a unidade $STACK_UNIT (systemctl --user stop/reset-failed falhou)." >&2
    exit 1
  fi

  run_in_stack_unit "$STACK_UNIT"
  exit $?
fi

if [[ -e "$STACK_STATE" ]]; then
  echo "[stack] ERRO: já existe uma stack registrada em $STACK_STATE." >&2
  echo "[stack]       Derrube a atual antes de subir outra: bash $SCRIPTS/stack-down.sh" >&2
  exit 1
fi

absolute_dir() {
  local label="$1" dir="$2" candidate
  if [[ -z "$dir" ]]; then
    echo "[stack] ERRO: $label não configurado (veja .env / .env.example)." >&2
    return 1
  fi
  if [[ "$dir" != /* ]]; then
    for candidate in "$dir" "$(dirname "$E2E_ROOT")/$dir" "$E2E_ROOT/$dir"; do
      if [[ -d "$candidate" ]]; then
        dir="$candidate"
        break
      fi
    done
  fi
  if [[ ! -d "$dir" ]]; then
    echo "[stack] ERRO: $label não é um diretório: $dir" >&2
    return 1
  fi
  (cd "$dir" && pwd -P)
}

require_git_repo() {
  local label="$1" dir="$2"
  if ! git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    echo "[stack] ERRO: $label não é um repositório git: $dir" >&2
    return 1
  fi
}

API_BASE="$(absolute_dir "API_DIR" "$API_DIR")"
FRONT_BASE="$(absolute_dir "FRONT_DIR" "$FRONT_DIR")"
require_git_repo "API_DIR" "$API_BASE"
require_git_repo "FRONT_DIR" "$FRONT_BASE"

if (( DO_FETCH == 1 )); then
  echo "[stack] git fetch origin (API: $API_BASE)..."
  git -C "$API_BASE" fetch origin
  echo "[stack] git fetch origin (front: $FRONT_BASE)..."
  git -C "$FRONT_BASE" fetch origin
fi

# Resolve a ref para um commit. Depois do fetch, nomes curtos ("main",
# "feat/x") preferem o remoto; refs já prefixadas e SHAs são usados como vieram.
resolve_ref() {
  local label="$1" repo="$2" ref="$3" candidate sha
  local -a candidates=()
  if [[ "$ref" == origin/* ]]; then
    candidates=("$ref")
  elif [[ "$ref" =~ ^[0-9a-fA-F]{7,40}$ ]]; then
    candidates=("$ref")
  else
    candidates=("origin/$ref" "$ref")
  fi
  for candidate in "${candidates[@]}"; do
    if sha="$(git -C "$repo" rev-parse --verify --quiet "${candidate}^{commit}")"; then
      printf '%s\n' "$sha"
      return 0
    fi
  done
  echo "[stack] ERRO: ref '$ref' não encontrada em $label ($repo)." >&2
  echo "[stack]       Use uma branch/tag/commit existente ou remova --no-fetch." >&2
  return 1
}

API_SHA="$(resolve_ref "API" "$API_BASE" "$API_REF")"
FRONT_SHA="$(resolve_ref "front" "$FRONT_BASE" "$FRONT_REF")"

# Falha cedo (antes de criar worktrees/estado) se as portas da stack já estão em uso.
waha_real_container_running() {
  command -v docker >/dev/null 2>&1 &&
    [[ "$(docker container inspect -f '{{.State.Running}}' "$E2E_WAHA_CONTAINER" 2>/dev/null || true)" == "true" ]]
}

check_ports_free() {
  local k env_out var port
  for ((k = 1; k <= JOBS; k++)); do
    env_out="$(bash "$SCRIPTS/workers-up.sh" --env "$k")"
    for var in E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT; do
      port="$(sed -n "s/^export $var=//p" <<<"$env_out")"
      if port_in_use "$port"; then
        echo "[stack] ERRO: porta $port ($var do w$k) já está ocupada." >&2
        echo "[stack]       Derrube a stack anterior antes: bash $SCRIPTS/stack-down.sh" >&2
        exit 1
      fi
    done
  done
  case "$WAHA_MODE" in
    mock)
      if port_in_use "$E2E_WAHA_PORT"; then
        echo "[stack] ERRO: porta $E2E_WAHA_PORT (Fake WAHA) já está ocupada." >&2
        echo "[stack]       Derrube o mock antes: bash $SCRIPTS/waha-mock-stop.sh" >&2
        exit 1
      fi
      ;;
    real)
      # Se o próprio container já está no ar, waha-real-start.sh o reaproveita;
      # qualquer outro processo na porta é conflito.
      if ! waha_real_container_running && port_in_use "$E2E_WAHA_PORT"; then
        echo "[stack] ERRO: porta $E2E_WAHA_PORT (WAHA real) já está ocupada." >&2
        echo "[stack]       Derrube o processo/container antes: bash $SCRIPTS/waha-real-stop.sh" >&2
        exit 1
      fi
      ;;
  esac
}
check_ports_free

STARTED_DB=0
STARTED_WAHA=0
STARTED_API=0
STARTED_PROXY=0
STARTED_WEB=0
STARTED_WORKERS=0
DB_PREEXISTING=0

if command -v docker >/dev/null 2>&1 &&
  docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq 'e2e-maestro-db'; then
  DB_PREEXISTING=1
fi

remove_worktree_path() {
  local repo="$1" wt="$2"
  if git -C "$repo" worktree list --porcelain 2>/dev/null | grep -Fxq "worktree $wt"; then
    git -C "$repo" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
  elif [[ -d "$wt" ]]; then
    rm -rf "$wt"
  fi
  git -C "$repo" worktree prune >/dev/null 2>&1 || true
}

prepare_worktree() {
  local label="$1" repo="$2" wt="$3" sha="$4" ref="$5"
  mkdir -p "$WORKTREES_DIR"
  if [[ -e "$wt" ]]; then
    echo "[stack] limpando worktree anterior de $label ($wt)..."
    remove_worktree_path "$repo" "$wt"
  fi
  echo "[stack] criando worktree de $label: $ref @ ${sha:0:12} -> $wt"
  git -C "$repo" worktree add --detach "$wt" "$sha" >/dev/null
}

write_state() {
  local created tmp
  created="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  tmp="$STACK_STATE.tmp.$$"
  {
    printf '# Stack E2E ativa — gerado por scripts/stack-up.sh em %s\n' "$created"
    printf 'STACK_CREATED_AT=%q\n' "$created"
    printf 'STACK_SYSTEMD_UNIT=%q\n' "${STACK_SYSTEMD_UNIT:-}"
    printf 'STACK_RUNS_DIR=%q\n' "$STACK_RUNS_DIR"
    printf 'STACK_JOBS=%q\n' "$JOBS"
    printf 'WAHA_MODE=%q\n' "$WAHA_MODE"
    printf 'WHATSAPP_DEV_REDIRECT_TO=%q\n' "$GUARD_REDIRECT"
    printf 'WHATSAPP_DEV_ALLOWLIST=%q\n' "$GUARD_ALLOWLIST"
    printf 'E2E_CORS_EXTRA_ORIGINS=%q\n' "$CORS_EXTRA"
    printf 'WAHA_START_STATUS=%q\n' "$WAHA_STATUS"
    case "$WAHA_MODE" in
      mock)
        printf 'WAHA_PORT=%q\n' "$E2E_WAHA_PORT"
        printf 'WAHA_BASE_URL=%q\n' "http://127.0.0.1:$E2E_WAHA_PORT"
        printf 'WAHA_SESSION=%q\n' "$E2E_WAHA_SESSION"
        ;;
      real)
        printf 'WAHA_CONTAINER=%q\n' "$E2E_WAHA_CONTAINER"
        printf 'WAHA_IMAGE=%q\n' "$E2E_WAHA_IMAGE"
        printf 'WAHA_VOLUME=%q\n' "$E2E_WAHA_VOLUME"
        printf 'WAHA_PORT=%q\n' "$E2E_WAHA_PORT"
        printf 'WAHA_BASE_URL=%q\n' "http://127.0.0.1:$E2E_WAHA_PORT"
        printf 'WAHA_SESSION=%q\n' "$E2E_WAHA_SESSION"
        ;;
    esac
    printf 'API_BASE_DIR=%q\n' "$API_BASE"
    printf 'API_BRANCH=%q\n' "$API_REF"
    printf 'API_SHA=%q\n' "$API_SHA"
    printf 'API_DIR=%q\n' "$API_WT"
    printf 'API_WORKTREE=%q\n' "$API_WT"
    printf 'FRONT_BASE_DIR=%q\n' "$FRONT_BASE"
    printf 'FRONT_BRANCH=%q\n' "$FRONT_REF"
    printf 'FRONT_SHA=%q\n' "$FRONT_SHA"
    printf 'FRONT_DIR=%q\n' "$FRONT_WT"
    printf 'FRONT_WORKTREE=%q\n' "$FRONT_WT"
  } >"$tmp"
  mv "$tmp" "$STACK_STATE"
}

rollback() {
  local rc="${1:-$?}"
  trap - ERR
  set +e
  echo "[stack] ERRO na subida (exit=$rc); revertendo o que já foi iniciado..." >&2
  if (( STARTED_WORKERS == 1 )); then
    bash "$SCRIPTS/workers-down.sh" "$JOBS" >/dev/null 2>&1
  fi
  if (( STARTED_WEB == 1 )); then
    bash "$SCRIPTS/web-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_PROXY == 1 )); then
    bash "$SCRIPTS/proxy-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_API == 1 )); then
    bash "$SCRIPTS/api-stop.sh" >/dev/null 2>&1
  fi
  if (( STARTED_WAHA == 1 )); then
    case "$WAHA_MODE" in
      real) bash "$SCRIPTS/waha-real-stop.sh" >/dev/null 2>&1 ;;
      mock) bash "$SCRIPTS/waha-mock-stop.sh" >/dev/null 2>&1 ;;
    esac
  fi
  if (( STARTED_DB == 1 && DB_PREEXISTING == 0 )); then
    bash "$SCRIPTS/db-down.sh" >/dev/null 2>&1
  fi
  remove_worktree_path "$API_BASE" "$API_WT"
  remove_worktree_path "$FRONT_BASE" "$FRONT_WT"
  rm -f "$STACK_STATE"
  echo "[stack] rollback concluído." >&2
  exit "$rc"
}
trap rollback ERR
trap 'rollback 130' INT TERM

mkdir -p "$RUNS_DIR"
prepare_worktree "API" "$API_BASE" "$API_WT" "$API_SHA" "$API_REF"
prepare_worktree "front" "$FRONT_BASE" "$FRONT_WT" "$FRONT_SHA" "$FRONT_REF"
write_state

# Os scripts de componente honram API_DIR/FRONT_DIR vindos do ambiente (lib.sh
# preserva esses overrides), então workers-up.sh também sobe a partir das worktrees.
export API_DIR="$API_WT"
export FRONT_DIR="$FRONT_WT"

# As flags são marcadas ANTES de cada subida: se o comando falhar no meio, o
# rollback também limpa o que ele chegou a iniciar (processo/container parcial).
echo "[stack] subindo Postgres (tmpfs, porta $E2E_DB_PORT)..."
STARTED_DB=1
bash "$SCRIPTS/db-up.sh"

# Guard de dev e modo do WAHA valem para todos os workers (api-start.sh repassa
# as variáveis ao bootRun; workers 2..N herdam o mesmo ambiente).
export E2E_WAHA_MODE="$WAHA_MODE"
export WHATSAPP_DEV_REDIRECT_TO="$GUARD_REDIRECT"
export WHATSAPP_DEV_ALLOWLIST="$GUARD_ALLOWLIST"
export E2E_CORS_EXTRA_ORIGINS="$CORS_EXTRA"
if [[ "$WAHA_MODE" != "none" ]]; then
  export WHATSAPP_NOTIFICATIONS_ENABLED=true
  export WHATSAPP_PROVIDER=waha
  export WAHA_BASE_URL="http://127.0.0.1:$E2E_WAHA_PORT"
  export WAHA_SESSION="$E2E_WAHA_SESSION"
  export WAHA_API_KEY="$E2E_WAHA_API_KEY"
fi

if [[ "$WAHA_MODE" == "mock" ]]; then
  echo "[stack] subindo Fake WAHA (porta $E2E_WAHA_PORT, sessão $E2E_WAHA_SESSION)..."
  STARTED_WAHA=1
  bash "$SCRIPTS/waha-mock-start.sh"
  if [[ -n "$WAHA_STATUS" ]]; then
    waha_mock_apply_status "$WAHA_STATUS"
  fi
elif [[ "$WAHA_MODE" == "real" ]]; then
  if [[ -z "$GUARD_REDIRECT" && -z "$GUARD_ALLOWLIST" ]]; then
    echo
    echo "[stack] !!! ATENÇÃO: --waha real SEM trava de dev de WhatsApp !!!"
    echo "[stack]     Este WAHA conecta um número real e a API pode notificar clientes."
    echo "[stack]     Refaça com --whatsapp-redirect-to <seu-numero> (recomendado)"
    echo "[stack]     ou --whatsapp-allowlist <csv> antes de conectar o celular."
    echo
  fi
  echo "[stack] subindo WAHA real em Docker (127.0.0.1:$E2E_WAHA_PORT, container $E2E_WAHA_CONTAINER)..."
  STARTED_WAHA=1
  bash "$SCRIPTS/waha-real-start.sh" --port "$E2E_WAHA_PORT" --session "$E2E_WAHA_SESSION"
fi

echo "[stack] subindo API ($API_REF @ ${API_SHA:0:12})..."
STARTED_API=1
bash "$SCRIPTS/api-start.sh" "$API_WT"

echo "[stack] subindo proxy de falhas (porta $E2E_PROXY_PORT -> API $E2E_API_PORT)..."
STARTED_PROXY=1
bash "$SCRIPTS/proxy-start.sh"

echo "[stack] subindo Flutter Web ($FRONT_REF @ ${FRONT_SHA:0:12})..."
STARTED_WEB=1
bash "$SCRIPTS/web-start.sh" "$FRONT_WT"

if (( JOBS > 1 )); then
  echo "[stack] subindo workers 2..$JOBS (mesmas worktrees, portas isoladas)..."
  STARTED_WORKERS=1
  bash "$SCRIPTS/workers-up.sh" "$JOBS"
fi

trap - ERR INT TERM

worker_port() {
  local k="$1" comp="$2" env_out api proxy web
  env_out="$(bash "$SCRIPTS/workers-up.sh" --env "$k")"
  api="$(sed -n 's/^export E2E_API_PORT=//p' <<<"$env_out")"
  proxy="$(sed -n 's/^export E2E_PROXY_PORT=//p' <<<"$env_out")"
  web="$(sed -n 's/^export E2E_WEB_PORT=//p' <<<"$env_out")"
  case "$comp" in
    api) printf '%s\n' "$api" ;;
    proxy) printf '%s\n' "$proxy" ;;
    web) printf '%s\n' "$web" ;;
  esac
}

# URL que o usuário abre no navegador/Maestro para o componente do worker k.
# Modo portless: a rota HTTPS da sessão (workers-up.sh --env exporta E2E_WEB_URL/
# E2E_PROXY_URL); modo legado: loopback + porta fixa, como sempre.
worker_url() {
  local k="$1" comp="$2" env_out url
  env_out="$(bash "$SCRIPTS/workers-up.sh" --env "$k")"
  case "$comp" in
    api)   url="http://127.0.0.1:$(sed -n 's/^export E2E_API_PORT=//p' <<<"$env_out")" ;;
    proxy) url="$(sed -n 's/^export E2E_PROXY_URL=//p' <<<"$env_out")" ;;
    web)   url="$(sed -n 's/^export E2E_WEB_URL=//p' <<<"$env_out")" ;;
    *)     url="" ;;
  esac
  if [[ -z "$url" ]]; then
    url="http://127.0.0.1:$(worker_port "$k" "$comp")"
    [[ "$comp" == web ]] && url="http://localhost:$(worker_port "$k" "$comp")"
  fi
  printf '%s\n' "$url"
}

print_summary() {
  local k runs_rel
  echo
  echo "=== STACK E2E ATIVA (jobs=$JOBS) ==="
  printf '  %-10s %s @ %s\n' "API" "$API_REF" "${API_SHA:0:12}"
  printf '  %-10s %s @ %s\n' "front" "$FRONT_REF" "${FRONT_SHA:0:12}"
  printf '  %-10s %s\n' "worktree" "${API_WT#"$E2E_ROOT"/} (API)"
  printf '  %-10s %s\n' "" "${FRONT_WT#"$E2E_ROOT"/} (front)"
  printf '  %-10s %s:%s (%s, tmpfs)\n' "Postgres" "$E2E_DB_HOST" "$E2E_DB_PORT" "$E2E_DB_NAME"
  if [[ "$WAHA_MODE" == "mock" ]]; then
    printf '  %-10s %s (sessão %s, mock; controle em /_mock/*)\n' \
      "Fake WAHA" "http://127.0.0.1:$E2E_WAHA_PORT" "$E2E_WAHA_SESSION"
  elif [[ "$WAHA_MODE" == "real" ]]; then
    printf '  %-10s %s (sessão %s, container %s)\n' \
      "WAHA real" "http://127.0.0.1:$E2E_WAHA_PORT" "$E2E_WAHA_SESSION" "$E2E_WAHA_CONTAINER"
  fi
  printf '  %-10s %s\n' "estado" "${STACK_STATE#"$E2E_ROOT"/}"
  if [[ -n "${STACK_SYSTEMD_UNIT:-}" ]]; then
    printf '  %-10s %s (%s)\n' "systemd" "$STACK_SYSTEMD_UNIT" "$(stack_unit_state "$STACK_SYSTEMD_UNIT")"
    printf '  %-10s systemctl --user status %s\n' "" "$STACK_SYSTEMD_UNIT"
  fi
  if [[ "$WAHA_MODE" != "none" ]]; then
    if [[ -n "$GUARD_REDIRECT" ]]; then
      echo
      echo "  === TRAVA DE DEV ATIVA (WhatsApp) ==="
      echo "  Todo envio vai para o número de teste $GUARD_REDIRECT (redirect)."
      if [[ -n "$GUARD_ALLOWLIST" ]]; then
        echo "  A allowlist também foi informada, mas o redirect vence."
      fi
    elif [[ -n "$GUARD_ALLOWLIST" ]]; then
      echo
      echo "  === TRAVA DE DEV ATIVA (WhatsApp) ==="
      echo "  Só $GUARD_ALLOWLIST_COUNT número(s) da allowlist recebem mensagens."
    elif [[ "$WAHA_MODE" == "real" ]]; then
      echo
      echo "  !!! ALERTA: WAHA REAL SEM TRAVA DE DEV !!!"
      echo "  A API pode enviar WhatsApp para clientes reais. Derrube a stack e"
      echo "  suba de novo com --whatsapp-redirect-to <seu-numero>."
    fi
  fi
  echo
  printf '  %-6s %-22s %-22s %-22s %s\n' "worker" "API" "proxy" "Flutter Web" "logs"
  for ((k = 1; k <= JOBS; k++)); do
    if (( k == 1 )); then
      runs_rel=".runs"
    else
      runs_rel=".runs/w$k"
    fi
    printf '  %-6s %-22s %-22s %-22s %s\n' \
      "w$k" \
      "$(worker_url "$k" api)" \
      "$(worker_url "$k" proxy)" \
      "$(worker_url "$k" web)" \
      "$runs_rel/{api,proxy,web}.log"
  done
  echo
  echo "Próximos passos:"
  echo "  bash $SCRIPTS/db-seed.sh --reset"
  echo "  bash $SCRIPTS/run-flow.sh $E2E_ROOT/flows/smoke_customers.yaml"
  if [[ "$WAHA_MODE" == "mock" ]]; then
    echo "  curl -s http://127.0.0.1:$E2E_WAHA_PORT/_mock/messages  # envios registrados"
    echo "  curl -s -X POST -H 'Content-Type: application/json' \\"
    echo "       -d '{\"status\":\"WORKING\"}' http://127.0.0.1:$E2E_WAHA_PORT/_mock/state"
  elif [[ "$WAHA_MODE" == "real" ]]; then
    echo "  # Conecte o celular: Flutter Web ($(worker_url 1 web)) >"
    echo "  #   Configurações > Mensagens > Conectar WhatsApp > escaneie o QR Code."
    echo "  # QR direto do WAHA (sem dashboard):"
    echo "  #   curl -s -H \"X-Api-Key: \$E2E_WAHA_API_KEY\" \\"
    echo "  #     http://127.0.0.1:$E2E_WAHA_PORT/api/$E2E_WAHA_SESSION/auth/qr -o qr.png"
    echo "  docker logs -f $E2E_WAHA_CONTAINER"
  fi
  echo "  bash $SCRIPTS/stack-procs.sh list"
  echo "  bash $SCRIPTS/stack-down.sh"
}

print_summary

if (( WATCH == 1 )); then
  echo
  bash "$SCRIPTS/stack-watch.sh" start
fi
