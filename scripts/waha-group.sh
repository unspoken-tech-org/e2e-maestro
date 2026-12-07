#!/usr/bin/env bash
# Liga/desliga o WhatsApp automático (Fake WAHA, sessão WORKING) na stack do ambiente
# atual (E2E_RUNS_DIR/E2E_API_PORT/E2E_WAHA_PORT; worker k: eval de workers-up.sh --env k)
# só enquanto roda o grupo `ocom` (run-suite.sh) ou um flow avulso que precise dele.
#
# Uso:
#   bash e2e-maestro/scripts/waha-group.sh up     # Fake WAHA WORKING + API com WAHA
#   bash e2e-maestro/scripts/waha-group.sh down   # desfaz tudo o que os `up` fizeram
#   bash e2e-maestro/scripts/waha-group.sh status
#   E2E_WAHA_SKIP_TEARDOWN_REBOOT=1 bash e2e-maestro/scripts/waha-group.sh down
#                                                 # idem, mas SEM religar a API (worker efêmero)
#
# up: sobe o Fake WAHA em :$E2E_WAHA_PORT se não estiver saudável (se já estava, grava o
# status/exists da sessão para o down restaurar), aplica a sessão WORKING e, se a API não
# subiu apontando para esse WAHA (marcador $E2E_RUNS_DIR/api.whatsapp), religa a API no
# MESMO código com WHATSAPP_NOTIFICATIONS_ENABLED=true, WHATSAPP_PROVIDER=waha,
# WAHA_BASE_URL e WAHA_SESSION/WAHA_API_KEY (= E2E_WAHA_SESSION/E2E_WAHA_API_KEY do .env).
# "Mesmo código" = $E2E_RUNS_DIR/api.source do api-start.sh (modo, repo, diretório e SHA,
# gravado também no modo posicional do stack-up.sh): com --ref religa `--ref <SHA>`; sem
# ref religa do mesmo diretório, só se o HEAD dele ainda for o SHA gravado. Sem registro
# confiável o up recusa (exit 1 -> WAHA_SETUP_FAIL) e nunca cai no API_DIR do .env.
# Na stack padrão (.runs) com o watchdog do `stack-up.sh --watch` ativo, o up o pausa
# (senão ele religaria a API sem WAHA na mesma porta) e o down o retoma. A API religada
# roda fora da unidade systemd do stack-up (sessão do chamador); o stack-down a derruba
# pelo api.pid como sempre.
# down: religa a API sem WAHA (mesma origem), para o Fake WAHA que o up subiu ou restaura
# o status anterior e retoma o watchdog. O estado ($E2E_RUNS_DIR/waha-group.state) é
# cumulativo: um up interrompido (Ctrl-C, worker morto) deixa o que fez registrado e o
# próximo up/down reaproveita; o down só apaga o que conseguiu desfazer.
#
# E2E_WAHA_SKIP_TEARDOWN_REBOOT=1 (só no `down`; WORKS-69): desfaz o resto normalmente
# (derruba o Fake WAHA / restaura a sessão, retoma o watchdog, limpa o estado) mas PULA o
# reboot que devolve a API ao modo noop (o `api-start.sh` de restauração). Use apenas
# quando a API vai ser derrubada logo depois — o worker efêmero que a suíte destrói em
# seguida (`run-suite.sh --jobs N`, worker k>=2, `ocom` como último grupo do worker).
# Sem a variável (ou `=0`) o teardown é o completo, como sempre: é o modo obrigatório no
# w1, em worker reutilizado/`--keep-workers` e em uso manual pela CLI.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

STATE="$RUNS_DIR/waha-group.state"
MARKER="$RUNS_DIR/api.whatsapp"
SOURCE_FILE="$RUNS_DIR/api.source"
# A API fala com o Fake WAHA por loopback (WAHA_BASE_URL) — no modo portless a porta é
# efêmera por stack, então WAHA_URL sai do E2E_WAHA_PORT resolvido em lib.sh. A rota
# https://w<k>-waha.<sessão>.localhost (WAHA_PUBLIC_URL) é só para inspeção manual.
WAHA_URL="http://127.0.0.1:$E2E_WAHA_PORT"
WAHA_PUBLIC_URL="$(e2e_waha_url)"
MOCK="http://$E2E_WAHA_HOST:$E2E_WAHA_PORT/_mock"

waha_up() { curl -fsS --max-time 2 "$MOCK/health" >/dev/null 2>&1; }
state_has() { [[ -f "$STATE" ]] && grep -q "^$1\(	\|\$\)" "$STATE"; }
state_get() { awk -F'\t' -v k="$1" '$1 == k { sub(/^[^\t]*\t/, ""); print; exit }' "$STATE"; }
state_add() { state_has "$1" || printf '%s\n' "$*" | tr ' ' '\t' >>"$STATE"; }
state_del() { [[ -f "$STATE" ]] || return 0; { grep -v "^$1\(	\|\$\)" "$STATE" || true; } >"$STATE.tmp"; mv "$STATE.tmp" "$STATE"; }
is_main_runs() { [[ "$(cd "$RUNS_DIR" && pwd -P)" == "$(cd "$E2E_ROOT/.runs" 2>/dev/null && pwd -P)" ]]; }
watch_alive() {
  local f="$E2E_ROOT/.runs/stack-watch.pid"
  [[ -f "$f" ]] && kill -0 "$(cat "$f" 2>/dev/null)" 2>/dev/null
}

# Origem da API no ar como "<modo> <repo> <dir> <sha>" (api.source); falha se não houver
# registro confiável para religar exatamente o mesmo código.
api_source() {
  local kind base dir sha
  [[ -f "$SOURCE_FILE" ]] || { echo "[waha-group] ERRO: sem $SOURCE_FILE (API subiu antes deste api-start.sh?); não religo para não cair no API_DIR do .env." >&2; return 1; }
  kind="$(sed -n '1p' "$SOURCE_FILE")"; base="$(sed -n '2p' "$SOURCE_FILE")"
  dir="$(sed -n '3p' "$SOURCE_FILE")"; sha="$(sed -n '4p' "$SOURCE_FILE")"
  [[ "$kind" =~ ^(ref|dir)$ && -n "$base" && -n "$dir" && "$sha" =~ ^[0-9a-f]{40}$ ]] || {
    echo "[waha-group] ERRO: $SOURCE_FILE incompleto (modo/dir/SHA); não religo a API." >&2; return 1; }
  printf '%s %s %s %s\n' "$kind" "$base" "$dir" "$sha"
}

# Confere que <modo> <repo> <dir> <sha> ainda reproduz o mesmo código.
source_ok() {
  local kind="$1" base="$2" dir="$3" sha="$4" head
  if [[ "$kind" == ref ]]; then
    git -C "$base" cat-file -e "${sha}^{commit}" 2>/dev/null && return 0
    echo "[waha-group] ERRO: SHA ${sha:0:12} não existe em $base; não religo a API." >&2
    return 1
  fi
  head="$(git -C "$dir" rev-parse HEAD 2>/dev/null || true)"
  [[ "$head" == "$sha" ]] && return 0
  echo "[waha-group] ERRO: $dir está em '${head:0:12}', não no SHA ${sha:0:12} com que a API subiu; não religo a API." >&2
  return 1
}

restart_api() { # <com_waha 0|1> <modo> <repo> <dir> <sha>
  local with="$1" kind="$2" base="$3" dir="$4" sha="$5" timeout="${E2E_API_TIMEOUT_SEC:-300}" got
  source_ok "$kind" "$base" "$dir" "$sha" || return 1
  bash "$E2E_ROOT/scripts/api-stop.sh" >/dev/null
  if [[ "$with" == 1 ]]; then
    export WHATSAPP_NOTIFICATIONS_ENABLED=true WHATSAPP_PROVIDER=waha
    export WAHA_BASE_URL="$WAHA_URL" WAHA_SESSION="$E2E_WAHA_SESSION" WAHA_API_KEY="$E2E_WAHA_API_KEY"
  else
    unset WHATSAPP_NOTIFICATIONS_ENABLED WHATSAPP_PROVIDER WAHA_BASE_URL WAHA_SESSION WAHA_API_KEY
  fi
  if [[ "$kind" == ref ]]; then
    bash "$E2E_ROOT/scripts/api-start.sh" --timeout "$timeout" --ref "$sha" "$base" | grep -E '^\[api\] (pronta|WhatsApp)' || true
  else
    bash "$E2E_ROOT/scripts/api-start.sh" --timeout "$timeout" "$dir" | grep -E '^\[api\] (pronta|WhatsApp)' || true
  fi
  curl -fsS --max-time 5 "http://127.0.0.1:$E2E_API_PORT/actuator/health" >/dev/null || return 1
  got="$(sed -n '4p' "$SOURCE_FILE" 2>/dev/null || true)"
  [[ "$got" == "$sha" ]] || { echo "[waha-group] ERRO: API religada em '${got:0:12}', esperado ${sha:0:12}." >&2; return 1; }
  # O health pode ser de uma API antiga que o api-stop não derrubou (api-start recusa e
  # o grep acima mascara): exige o marcador coerente com o modo pedido.
  got="$(cat "$MARKER" 2>/dev/null || true)"
  if [[ "$with" == 1 && "$got" != "waha $WAHA_URL" ]] || [[ "$with" == 0 && -n "$got" ]]; then
    echo "[waha-group] ERRO: API :$E2E_API_PORT com marcador '${got:-noop}' após religar (esperado $([[ "$with" == 1 ]] && echo "waha $WAHA_URL" || echo noop))." >&2
    return 1
  fi
  echo "[waha-group] API :$E2E_API_PORT de pé em ${sha:0:12} ($kind $dir)."
}

do_up() {
  local snap src
  touch "$STATE"
  if ! waha_up; then
    state_add waha_started
    bash "$E2E_ROOT/scripts/waha-mock-start.sh" | grep -E '^\[waha\] pronto' || true
    waha_up || { echo "[waha-group] ERRO: Fake WAHA não subiu em :$E2E_WAHA_PORT." >&2; return 1; }
  elif ! state_has waha_started && ! state_has waha_status; then
    # Fake WAHA de outro dono (stack-up --waha mock): guarda status/exists para restaurar.
    snap="$(curl -fsS --max-time 5 "$MOCK/state" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps({"status": d["status"], "exists": d["exists"]}, separators=(",", ":")))')" || {
      echo "[waha-group] ERRO: não consegui ler $MOCK/state para guardar o status atual." >&2; return 1; }
    state_add waha_status "$snap"
  fi
  waha_mock_apply_status WORKING
  if [[ "$(cat "$MARKER" 2>/dev/null)" == "waha $WAHA_URL" ]]; then
    echo "[waha-group] WhatsApp ligado (Fake WAHA $WAHA_URL, sessão WORKING; API já apontava para ele)."
    return 0
  fi
  if [[ ! -f "$RUNS_DIR/api.pid" ]] || ! kill -0 "$(cat "$RUNS_DIR/api.pid")" 2>/dev/null; then
    echo "[waha-group] ERRO: API :$E2E_API_PORT sem api.pid vivo em $RUNS_DIR (não subiu pelo api-start.sh); não dá para religá-la com WAHA." >&2
    return 1
  fi
  src="$(api_source)" || return 1
  # shellcheck disable=SC2086 # src = 4 campos sem espaço
  source_ok $src || return 1
  if is_main_runs && watch_alive; then
    echo "[waha-group] pausando o watchdog da stack (stack-watch.sh) enquanto a API roda com WAHA..."
    state_add watch_paused
    bash "$E2E_ROOT/scripts/stack-watch.sh" stop >/dev/null
  fi
  # Primeiro registro vence (é a origem sem WAHA para a qual o down volta), salvo se a
  # API está hoje sem WAHA em outra origem: alguém a trocou depois de um down que falhou,
  # e o registro velho religaria código antigo.
  if state_has api_restarted && [[ -z "$(cat "$MARKER" 2>/dev/null)" ]] \
    && [[ "$(state_get api_restarted | tr '\t' ' ')" != "$src" ]]; then
    echo "[waha-group] registro api_restarted antigo descartado; API atual: ${src##* }." >&2
    state_del api_restarted
  fi
  # shellcheck disable=SC2086
  state_add api_restarted $src
  echo "[waha-group] religando a API :$E2E_API_PORT com WAHA $WAHA_URL (${src##* })..."
  # shellcheck disable=SC2086
  restart_api 1 $src
  echo "[waha-group] WhatsApp ligado (Fake WAHA $WAHA_URL, sessão WORKING)."
}

do_down() {
  local rc=0 keep=() src prev
  if [[ ! -s "$STATE" ]]; then
    rm -f "$STATE"
    echo "[waha-group] nada a desfazer."
    return 0
  fi
  if state_has api_restarted; then
    src="$(state_get api_restarted | tr '\t' ' ')"
    if [[ "${E2E_WAHA_SKIP_TEARDOWN_REBOOT:-0}" == "1" ]]; then
      # Worker efêmero: a API e a stack inteira caem no workers-down logo depois, então
      # o boot de restauração (API sem WAHA) não serve a ninguém. Derruba o Fake WAHA e
      # limpa o estado; a API segue com WAHA até o worker morrer.
      echo "[waha-group] pulando o reboot de restauração da API :$E2E_API_PORT (E2E_WAHA_SKIP_TEARDOWN_REBOOT=1: worker efêmero será derrubado; 1 boot economizado)."
    elif [[ -z "$(cat "$MARKER" 2>/dev/null)" ]] && [[ "$(sed -n '4p' "$SOURCE_FILE" 2>/dev/null)" == "${src##* }" ]] \
      && curl -fsS --max-time 5 "http://127.0.0.1:$E2E_API_PORT/actuator/health" >/dev/null 2>&1; then
      echo "[waha-group] API :$E2E_API_PORT já está sem WAHA em ${src##* }."
    else
      echo "[waha-group] religando a API :$E2E_API_PORT sem WAHA (${src##* })..."
      # shellcheck disable=SC2086
      restart_api 0 $src || { rc=1; keep+=("$(grep '^api_restarted' "$STATE" | head -1)"); }
    fi
  fi
  if state_has waha_started; then
    bash "$E2E_ROOT/scripts/waha-mock-stop.sh" || { rc=1; keep+=(waha_started); }
  elif state_has waha_status; then
    prev="$(state_get waha_status)"
    if curl -fsS --max-time 5 -X POST -H 'Content-Type: application/json' -d "$prev" "$MOCK/state" >/dev/null; then
      echo "[waha-group] sessão do Fake WAHA restaurada: $prev."
    else
      echo "[waha-group] ERRO: falha ao restaurar a sessão do Fake WAHA ($prev)." >&2
      rc=1; keep+=("$(grep '^waha_status' "$STATE" | head -1)")
    fi
  fi
  if state_has watch_paused; then
    if (( rc == 0 )); then
      bash "$E2E_ROOT/scripts/stack-watch.sh" start || { rc=1; keep+=(watch_paused); }
    else
      echo "[waha-group] watchdog segue pausado até o down concluir." >&2
      keep+=(watch_paused)
    fi
  fi
  if (( ${#keep[@]} > 0 )); then
    printf '%s\n' "${keep[@]}" >"$STATE"
    echo "[waha-group] ERRO: down incompleto; pendências em $STATE (rode down de novo)." >&2
  else
    rm -f "$STATE"
  fi
  return "$rc"
}

cmd="${1:-status}"
case "$cmd" in
  up|down)
    mkdir -p "$RUNS_DIR"
    # Serializa up/down do mesmo ambiente (trap do worker x cleanup do orquestrador).
    # -o: o fd do lock não vaza para a API/Fake WAHA (setsid), que o segurariam.
    exec flock -o "$RUNS_DIR/waha-group.lock" bash "$0" "_$cmd"
    ;;
  _up|_down) "do_${cmd#_}" ;;
  status)
    echo "api.whatsapp: $(cat "$MARKER" 2>/dev/null || echo '(noop)')"
    echo "api.source: $({ tr '\n' ' ' <"$SOURCE_FILE"; } 2>/dev/null || echo '(ausente)')"
    if waha_up; then
      echo "Fake WAHA: no ar em $WAHA_URL"
      [[ "$E2E_PORTLESS" == 1 ]] && echo "Fake WAHA (rota da sessão): $WAHA_PUBLIC_URL"
    else
      echo "Fake WAHA: fora do ar ($WAHA_URL)"
    fi
    if [[ -s "$STATE" ]]; then echo "estado do up:"; cat "$STATE"; fi
    exit 0
    ;;
  *) sed -n '2,37p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac
