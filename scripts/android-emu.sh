#!/usr/bin/env bash
# Orquestra emulador AVD local / dispositivo físico Android para o Patrol Android.
#
# Uso:
#   android-emu.sh up [--avd <name>] [--device <serial>] [--proxy-port <port>] [--s3-port <port>]
#   android-emu.sh capture-failure <serial> <out_dir>
#   android-emu.sh down [--serial <serial>]
#   android-emu.sh status
set -euo pipefail

RUNTIME_DIR="${E2E_RUNTIME_DIR:-/tmp/workshop-e2e-android}"
STATE_FILE="$RUNTIME_DIR/state.env"
DEFAULT_AVD="Medium_Phone_API_36.1"
BOOT_TIMEOUT_SEC="${E2E_ANDROID_BOOT_TIMEOUT:-180}"

SDK_DIR=""
ADB_BIN=""
EMULATOR_BIN=""

usage() {
  cat <<'EOF'
Uso: android-emu.sh <subcomando> [opções]

Subcomandos:
  up [--avd <name>] [--device <serial>] [--proxy-port <port>] [--s3-port <port>]
      Sobe/reutiliza um AVD local ou valida um dispositivo físico (--device).
      Imprime "ANDROID_SERIAL=<serial>" em stdout na última linha.
      Defaults: AVD=Medium_Phone_API_36.1 (ou E2E_ANDROID_AVD), proxy=8086, s3=7070.
  capture-failure <serial> <out_dir>
      Salva logcat.txt e screen.png (best-effort) em <out_dir>.
  down [--serial <serial>]
      Remove adb reverse e encerra apenas o emulador iniciado por este script.
      Dispositivos físicos (--device) e emuladores externos nunca são encerrados.
  status
      Leitura passiva: estado salvo, dispositivos adb e adb reverse --list.
EOF
}

resolve_sdk_dir() {
  local candidate
  for candidate in "${ANDROID_SDK_ROOT:-}" "${ANDROID_HOME:-}" "$HOME/Android/Sdk"; do
    if [[ -n "$candidate" && -d "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done
  return 1
}

resolve_tools() {
  local sdk=""
  sdk="$(resolve_sdk_dir || true)"
  SDK_DIR="$sdk"

  ADB_BIN=""
  if [[ -n "$sdk" && -x "$sdk/platform-tools/adb" ]]; then
    ADB_BIN="$sdk/platform-tools/adb"
  elif command -v adb >/dev/null 2>&1; then
    ADB_BIN="$(command -v adb)"
  fi

  EMULATOR_BIN=""
  if [[ -n "$sdk" && -x "$sdk/emulator/emulator" ]]; then
    EMULATOR_BIN="$sdk/emulator/emulator"
  elif command -v emulator >/dev/null 2>&1; then
    EMULATOR_BIN="$(command -v emulator)"
  fi
}

require_adb() {
  if [[ -z "$ADB_BIN" ]]; then
    echo "[android-emu] ERRO: adb não encontrado. Defina ANDROID_SDK_ROOT/ANDROID_HOME ou instale platform-tools." >&2
    return 1
  fi
}

require_emulator() {
  if [[ -z "$EMULATOR_BIN" ]]; then
    echo "[android-emu] ERRO: emulator não encontrado. Defina ANDROID_SDK_ROOT/ANDROID_HOME ou instale o pacote emulator." >&2
    return 1
  fi
}

validate_port() {
  local port="$1"
  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 ))
}

state_get() {
  local key="$1"
  [[ -f "$STATE_FILE" ]] || return 0
  sed -n "s/^${key}=//p" "$STATE_FILE" | head -n 1 | tr -d '\r'
}

write_state() {
  local managed="$1" serial="$2" pid="$3" avd="$4" proxy_port="$5" s3_port="$6"
  mkdir -p "$RUNTIME_DIR"
  local tmp="$STATE_FILE.tmp.$$"
  {
    printf 'MANAGED_EMU=%s\n' "$managed"
    printf 'ANDROID_SERIAL=%s\n' "$serial"
    printf 'EMULATOR_PID=%s\n' "$pid"
    printf 'AVD_NAME=%s\n' "$avd"
    printf 'PROXY_PORT=%s\n' "$proxy_port"
    printf 'S3_PORT=%s\n' "$s3_port"
  } >"$tmp"
  mv -f "$tmp" "$STATE_FILE"
}

list_devices_tsv() {
  "$ADB_BIN" devices 2>/dev/null | awk 'NR > 1 && NF >= 2 { print $1 "\t" $2 }' || true
}

device_state() {
  local serial="$1"
  "$ADB_BIN" devices 2>/dev/null | awk -v target="$serial" 'NR > 1 && $1 == target { print $2; exit }' || true
}

list_emulators() {
  "$ADB_BIN" devices 2>/dev/null | awk 'NR > 1 && $1 ~ /^emulator-/ && $2 == "device" { print $1 }' || true
}

list_all_emulators() {
  "$ADB_BIN" devices 2>/dev/null | awk 'NR > 1 && $1 ~ /^emulator-/ { print $1 }' || true
}

contains_line() {
  local needle="$1" haystack="$2"
  grep -Fxq -- "$needle" <<< "$haystack"
}

boot_completed() {
  local serial="$1" value=""
  value="$(timeout 5 "$ADB_BIN" -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r\n' || true)"
  [[ "$value" == "1" ]]
}

wait_for_boot() {
  local serial="$1" pid="${2:-}"
  local deadline=$((SECONDS + BOOT_TIMEOUT_SEC))
  local remaining

  remaining=$((deadline - SECONDS))
  if (( remaining <= 0 )) || ! timeout "$remaining" "$ADB_BIN" -s "$serial" wait-for-device >/dev/null 2>&1; then
    echo "[android-emu] ERRO: timeout (${BOOT_TIMEOUT_SEC}s) em adb -s $serial wait-for-device." >&2
    return 1
  fi

  while true; do
    if boot_completed "$serial"; then
      return 0
    fi
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      echo "[android-emu] ERRO: emulador (pid=$pid) encerrou antes do boot completar. Veja $RUNTIME_DIR/emulator.log." >&2
      return 1
    fi
    if (( SECONDS >= deadline )); then
      echo "[android-emu] ERRO: timeout (${BOOT_TIMEOUT_SEC}s) aguardando sys.boot_completed=1 em $serial." >&2
      return 1
    fi
    sleep 1
  done
}

apply_reverse() {
  local serial="$1" proxy_port="$2" s3_port="$3"
  echo "[android-emu] aplicando adb reverse tcp:$proxy_port e tcp:$s3_port em $serial..." >&2
  if ! "$ADB_BIN" -s "$serial" reverse "tcp:$proxy_port" "tcp:$proxy_port"; then
    echo "[android-emu] ERRO: falha ao aplicar adb reverse tcp:$proxy_port em $serial." >&2
    return 1
  fi
  if ! "$ADB_BIN" -s "$serial" reverse "tcp:$s3_port" "tcp:$s3_port"; then
    echo "[android-emu] ERRO: falha ao aplicar adb reverse tcp:$s3_port em $serial." >&2
    return 1
  fi
}

cmd_up() {
  local avd_name="${E2E_ANDROID_AVD:-$DEFAULT_AVD}"
  local avd_explicit=0
  if [[ -n "${E2E_ANDROID_AVD:-}" ]]; then
    avd_explicit=1
  fi
  local device_serial=""
  local proxy_port="${E2E_PROXY_PORT:-8086}"
  local s3_port="${E2E_S3_PORT:-7070}"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --avd)
        if [[ $# -lt 2 ]]; then echo "[android-emu] ERRO: --avd exige um valor." >&2; return 2; fi
        avd_name="$2"
        avd_explicit=1
        shift 2
        ;;
      --avd=*) avd_name="${1#*=}"; avd_explicit=1; shift ;;
      --device)
        if [[ $# -lt 2 ]]; then echo "[android-emu] ERRO: --device exige um serial." >&2; return 2; fi
        device_serial="$2"
        shift 2
        ;;
      --device=*) device_serial="${1#*=}"; shift ;;
      --proxy-port)
        if [[ $# -lt 2 ]]; then echo "[android-emu] ERRO: --proxy-port exige uma porta." >&2; return 2; fi
        proxy_port="$2"
        shift 2
        ;;
      --proxy-port=*) proxy_port="${1#*=}"; shift ;;
      --s3-port)
        if [[ $# -lt 2 ]]; then echo "[android-emu] ERRO: --s3-port exige uma porta." >&2; return 2; fi
        s3_port="$2"
        shift 2
        ;;
      --s3-port=*) s3_port="${1#*=}"; shift ;;
      -h|--help) usage; return 0 ;;
      *)
        echo "[android-emu] ERRO: argumento desconhecido em up: $1" >&2
        return 2
        ;;
    esac
  done

  if ! validate_port "$proxy_port"; then
    echo "[android-emu] ERRO: --proxy-port inválida: '$proxy_port'." >&2
    return 2
  fi
  if ! validate_port "$s3_port"; then
    echo "[android-emu] ERRO: --s3-port inválida: '$s3_port'." >&2
    return 2
  fi

  resolve_tools
  require_adb || return 1

  if [[ -n "$device_serial" ]]; then
    local state=""
    state="$(device_state "$device_serial")"
    if [[ "$state" != "device" ]]; then
      local connected=""
      connected="$(list_devices_tsv)"
      echo "[android-emu] ERRO: dispositivo '$device_serial' não está pronto (state='${state:-ausente}'; esperado 'device')." >&2
      if [[ -n "$connected" ]]; then
        local s st
        echo "[android-emu] Dispositivos conectados:" >&2
        while IFS=$'\t' read -r s st; do
          if [[ -n "$s" ]]; then echo "  $s  $st" >&2; fi
        done <<< "$connected"
      fi
      return 1
    fi
    write_state "0" "$device_serial" "" "" "$proxy_port" "$s3_port"
    apply_reverse "$device_serial" "$proxy_port" "$s3_port" || return 1
    echo "[android-emu] dispositivo físico pronto: $device_serial (MANAGED_EMU=0; animações não alteradas)." >&2
    printf 'ANDROID_SERIAL=%s\n' "$device_serial"
    return 0
  fi

  local existing_emulators=""
  existing_emulators="$(list_emulators)"
  local serial=""
  local managed="0"
  local emulator_pid=""
  local candidate=""

  if [[ -n "$existing_emulators" ]]; then
    while IFS= read -r candidate; do
      if [[ -n "$candidate" ]]; then
        serial="$candidate"
        break
      fi
    done <<< "$existing_emulators"
  fi

  if [[ -n "$serial" ]]; then
    local prev_serial="" prev_managed="" prev_pid=""
    prev_serial="$(state_get ANDROID_SERIAL)"
    prev_managed="$(state_get MANAGED_EMU)"
    prev_pid="$(state_get EMULATOR_PID)"
    if [[ "$prev_serial" == "$serial" && "$prev_managed" == "1" ]]; then
      managed="1"
      emulator_pid="$prev_pid"
    fi
    write_state "$managed" "$serial" "$emulator_pid" "" "$proxy_port" "$s3_port"
    echo "[android-emu] reutilizando emulador existente: $serial (MANAGED_EMU=$managed)." >&2
    if ! wait_for_boot "$serial" "$emulator_pid"; then
      return 1
    fi
  else
    require_emulator || return 1
    local available_avds=""
    available_avds="$("$EMULATOR_BIN" -list-avds 2>/dev/null || true)"
    if ! contains_line "$avd_name" "$available_avds"; then
      if [[ "$avd_explicit" == "0" && -n "$available_avds" ]]; then
        local fallback_avd=""
        fallback_avd="$(head -n1 <<<"$available_avds" | tr -d '\r')"
        echo "[android-emu] AVISO: AVD padrão '$avd_name' não encontrado; usando primeiro AVD disponível: '$fallback_avd'." >&2
        avd_name="$fallback_avd"
      else
        echo "[android-emu] ERRO: AVD '$avd_name' não encontrado. AVDs disponíveis:" >&2
        if [[ -n "$available_avds" ]]; then
          printf '%s\n' "$available_avds" | sed 's/^/  /' >&2
        else
          echo "  (nenhum)" >&2
        fi
        return 1
      fi
    fi

    local before_emulators=""
    before_emulators="$(list_all_emulators)"

    mkdir -p "$RUNTIME_DIR"
    local emulator_log="$RUNTIME_DIR/emulator.log"
    echo "[android-emu] iniciando AVD '$avd_name' em background (log: $emulator_log)..." >&2
    nohup "$EMULATOR_BIN" -avd "$avd_name" \
      -no-window -no-audio -no-boot-anim \
      -gpu swiftshader_indirect -no-snapshot \
      -camera-back virtualscene \
      >"$emulator_log" 2>&1 </dev/null &
    emulator_pid="$!"

    local deadline=$((SECONDS + BOOT_TIMEOUT_SEC))
    while (( SECONDS < deadline )); do
      if ! kill -0 "$emulator_pid" 2>/dev/null; then
        echo "[android-emu] ERRO: emulador encerrou antes de aparecer no adb. Últimas linhas de $emulator_log:" >&2
        tail -n 30 "$emulator_log" >&2 || true
        rm -f "$STATE_FILE"
        return 1
      fi
      local current_emulators=""
      current_emulators="$(list_emulators)"
      if [[ -n "$current_emulators" ]]; then
        while IFS= read -r candidate; do
          if [[ -n "$candidate" ]] && ! contains_line "$candidate" "$before_emulators"; then
            serial="$candidate"
            break
          fi
        done <<< "$current_emulators"
      fi
      if [[ -n "$serial" ]]; then break; fi
      sleep 1
    done

    if [[ -z "$serial" ]]; then
      echo "[android-emu] ERRO: timeout (${BOOT_TIMEOUT_SEC}s) aguardando o emulador aparecer no adb." >&2
      kill "$emulator_pid" 2>/dev/null || true
      rm -f "$STATE_FILE"
      return 1
    fi

    managed="1"
    write_state "$managed" "$serial" "$emulator_pid" "$avd_name" "$proxy_port" "$s3_port"
    if ! wait_for_boot "$serial" "$emulator_pid"; then
      "$ADB_BIN" -s "$serial" emu kill >/dev/null 2>&1 || true
      kill "$emulator_pid" 2>/dev/null || true
      rm -f "$STATE_FILE"
      return 1
    fi
  fi

  if [[ "$managed" == "1" ]]; then
    "$ADB_BIN" -s "$serial" shell settings put global window_animation_scale 0 >/dev/null 2>&1 || true
    "$ADB_BIN" -s "$serial" shell settings put global transition_animation_scale 0 >/dev/null 2>&1 || true
    "$ADB_BIN" -s "$serial" shell settings put global animator_duration_scale 0 >/dev/null 2>&1 || true
  fi

  apply_reverse "$serial" "$proxy_port" "$s3_port" || return 1
  echo "[android-emu] pronto: $serial (MANAGED_EMU=$managed; reverse proxy=$proxy_port s3=$s3_port)." >&2
  printf 'ANDROID_SERIAL=%s\n' "$serial"
}

cmd_capture_failure() {
  if [[ $# -ne 2 || -z "${1:-}" || -z "${2:-}" ]]; then
    echo "Uso: android-emu.sh capture-failure <serial> <out_dir>" >&2
    return 2
  fi
  local serial="$1" out_dir="$2"
  resolve_tools
  if ! mkdir -p "$out_dir"; then
    echo "[android-emu] ERRO: não foi possível criar $out_dir." >&2
    return 1
  fi
  if [[ -z "$ADB_BIN" ]]; then
    echo "[android-emu] AVISO: adb não encontrado; captura ignorada." >&2
    return 0
  fi

  local log_tmp="$out_dir/.logcat.$$.tmp"
  local screen_tmp="$out_dir/.screen.$$.tmp"
  local capture_timeout="${E2E_ANDROID_CAPTURE_TIMEOUT:-20}"
  rm -f "$log_tmp" "$screen_tmp"

  if timeout "$capture_timeout" "$ADB_BIN" -s "$serial" logcat -d >"$log_tmp" 2>/dev/null; then
    mv -f "$log_tmp" "$out_dir/logcat.txt"
    echo "[android-emu] logcat salvo em $out_dir/logcat.txt" >&2
  else
    rm -f "$log_tmp"
    echo "[android-emu] AVISO: falha ao capturar logcat de $serial." >&2
  fi

  if timeout "$capture_timeout" "$ADB_BIN" -s "$serial" exec-out screencap -p >"$screen_tmp" 2>/dev/null && [[ -s "$screen_tmp" ]]; then
    mv -f "$screen_tmp" "$out_dir/screen.png"
    echo "[android-emu] screenshot salvo em $out_dir/screen.png" >&2
  else
    rm -f "$screen_tmp"
    echo "[android-emu] AVISO: falha ao capturar screenshot de $serial." >&2
  fi
  return 0
}

cmd_down() {
  local explicit_serial=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --serial)
        if [[ $# -lt 2 ]]; then echo "[android-emu] ERRO: --serial exige um serial." >&2; return 2; fi
        explicit_serial="$2"
        shift 2
        ;;
      --serial=*) explicit_serial="${1#*=}"; shift ;;
      -h|--help) usage; return 0 ;;
      *)
        echo "[android-emu] ERRO: argumento desconhecido em down: $1" >&2
        return 2
        ;;
    esac
  done

  resolve_tools
  local state_serial="" state_managed="" state_pid=""
  local state_proxy_port="" state_s3_port=""
  state_serial="$(state_get ANDROID_SERIAL)"
  state_managed="$(state_get MANAGED_EMU)"
  state_pid="$(state_get EMULATOR_PID)"
  state_proxy_port="$(state_get PROXY_PORT)"
  state_s3_port="$(state_get S3_PORT)"

  local serial="$explicit_serial"
  if [[ -z "$serial" ]]; then
    serial="$state_serial"
  fi
  if [[ -z "$serial" ]]; then
    echo "[android-emu] ERRO: nenhum serial informado (--serial) e nenhum estado em $STATE_FILE." >&2
    return 2
  fi

  local has_state=0
  if [[ -f "$STATE_FILE" && ( -z "$state_serial" || "$state_serial" == "$serial" ) ]]; then
    has_state=1
  fi
  local reverse_proxy_port="" reverse_s3_port=""
  if [[ "$has_state" == "1" ]]; then
    reverse_proxy_port="$state_proxy_port"
    reverse_s3_port="$state_s3_port"
  fi
  reverse_proxy_port="${reverse_proxy_port:-${E2E_PROXY_PORT:-}}"
  reverse_s3_port="${reverse_s3_port:-${E2E_S3_PORT:-}}"

  if [[ -n "$ADB_BIN" ]]; then
    if [[ "$has_state" == "1" || -n "$reverse_proxy_port" || -n "$reverse_s3_port" ]]; then
      local removed_reverse=0
      if [[ -n "$reverse_proxy_port" ]]; then
        "$ADB_BIN" -s "$serial" reverse --remove "tcp:${reverse_proxy_port}" >/dev/null 2>&1 || true
        removed_reverse=1
      fi
      if [[ -n "$reverse_s3_port" ]]; then
        "$ADB_BIN" -s "$serial" reverse --remove "tcp:${reverse_s3_port}" >/dev/null 2>&1 || true
        removed_reverse=1
      fi
      if [[ "$removed_reverse" == "1" ]]; then
        echo "[android-emu] adb reverse das portas gerenciadas removido (best-effort) para $serial." >&2
      else
        echo "[android-emu] estado sem portas conhecidas; adb reverse preservado em $serial." >&2
      fi
    else
      "$ADB_BIN" -s "$serial" reverse --remove-all >/dev/null 2>&1 || true
      echo "[android-emu] adb reverse removido (best-effort) para $serial." >&2
    fi
  else
    echo "[android-emu] AVISO: adb não encontrado; adb reverse não removido." >&2
  fi

  local managed_match=0
  if [[ "$state_managed" == "1" && "$state_serial" == "$serial" && "$serial" == emulator-* ]]; then
    managed_match=1
  fi

  if [[ "$managed_match" == "1" ]]; then
    if [[ -n "$ADB_BIN" ]]; then
      "$ADB_BIN" -s "$serial" emu kill >/dev/null 2>&1 || true
    fi
    if [[ -n "$state_pid" ]]; then
      local attempts=0
      while (( attempts < 20 )) && kill -0 "$state_pid" 2>/dev/null; do
        sleep 0.25
        attempts=$((attempts + 1))
      done
      if kill -0 "$state_pid" 2>/dev/null; then
        kill -TERM "$state_pid" 2>/dev/null || true
        sleep 0.5
        if kill -0 "$state_pid" 2>/dev/null; then
          kill -KILL "$state_pid" 2>/dev/null || true
        fi
      fi
    fi
    echo "[android-emu] emulador gerenciado $serial encerrado." >&2
  else
    echo "[android-emu] $serial preservado (MANAGED_EMU=${state_managed:-0}; dispositivo físico ou emulador externo)." >&2
  fi

  if [[ -f "$STATE_FILE" && ( -z "$state_serial" || "$state_serial" == "$serial" ) ]]; then
    rm -f "$STATE_FILE"
  fi
  return 0
}

cmd_status() {
  if [[ $# -gt 0 ]]; then
    echo "[android-emu] ERRO: status não aceita argumentos." >&2
    return 2
  fi
  resolve_tools
  echo "SDK=${SDK_DIR:-<não encontrado>}"
  echo "ADB=${ADB_BIN:-<não encontrado>}"
  echo "EMULATOR=${EMULATOR_BIN:-<não encontrado>}"
  echo "STATE=${STATE_FILE}"
  if [[ -f "$STATE_FILE" ]]; then
    echo "MANAGED_EMU=$(state_get MANAGED_EMU)"
    echo "ANDROID_SERIAL=$(state_get ANDROID_SERIAL)"
    echo "EMULATOR_PID=$(state_get EMULATOR_PID)"
    echo "AVD_NAME=$(state_get AVD_NAME)"
    echo "PROXY_PORT=$(state_get PROXY_PORT)"
    echo "S3_PORT=$(state_get S3_PORT)"
  else
    echo "(sem estado salvo)"
  fi

  if [[ -z "$ADB_BIN" ]]; then
    echo "[android-emu] ERRO: adb não encontrado; não é possível listar dispositivos." >&2
    return 1
  fi

  local devices=""
  devices="$(list_devices_tsv)"
  echo "--- dispositivos adb ---"
  if [[ -z "$devices" ]]; then
    echo "(nenhum emulador ou dispositivo ativo)"
    return 0
  fi

  local active_emulator="" active_physical=""
  local s="" st="" rev="" line=""
  while IFS=$'\t' read -r s st; do
    if [[ -z "$s" ]]; then continue; fi
    echo "$s ($st)"
    if [[ "$st" == "device" ]]; then
      if [[ "$s" == emulator-* ]]; then
        active_emulator="$s"
      elif [[ -n "$active_physical" ]]; then
        active_physical="$active_physical $s"
      else
        active_physical="$s"
      fi
      rev="$("$ADB_BIN" -s "$s" reverse --list 2>/dev/null || true)"
      if [[ -z "$rev" ]]; then
        echo "  reverse: (nenhum)"
      else
        while IFS= read -r line; do
          if [[ -n "$line" ]]; then echo "  reverse: $line"; fi
        done <<< "$rev"
      fi
    else
      echo "  reverse: (dispositivo não está em state=device)"
    fi
  done <<< "$devices"
  echo "Resumo: emulador=${active_emulator:-nenhum} | dispositivo_fisico=${active_physical:-nenhum}"
  return 0
}

main() {
  local cmd="${1:-}"
  if [[ $# -gt 0 ]]; then
    shift
  fi
  case "$cmd" in
    up) cmd_up "$@" ;;
    capture-failure) cmd_capture_failure "$@" ;;
    down) cmd_down "$@" ;;
    status) cmd_status "$@" ;;
    -h|--help|help|"") usage ;;
    *)
      echo "[android-emu] ERRO: subcomando desconhecido: $cmd" >&2
      usage >&2
      exit 2
      ;;
  esac
}

main "$@"
