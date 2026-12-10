#!/usr/bin/env bash
# Teste do escalonador LPT do run-suite.sh (WORKS-64, WORKS-60 e WORKS-69): cobertura
# dos grupos/flows default sem duplicação nem omissão, desbalanceamento estimado entre
# workers < 15% para --jobs 1..4 (a CLI aceita 1..6 desde o portless/WORKS-60; 4 é
# testado aqui para garantir que o escalonador é genérico e não tem divisão hardcoded)
# e as regras do grupo `ocom` (Fake WAHA): sempre o ÚLTIMO da fila do worker, nunca no
# w1 com 2+ workers ativos e nunca antes do `ocomoff` (que precisa da API em noop).
#
# Não toca na stack: só carrega as funções de run-suite.sh (RUN_SUITE_SOURCE_ONLY=1).
# Uso: bash e2e-maestro/scripts/test-lpt.sh
set -uo pipefail
# shellcheck disable=SC2317 # funções chamadas depois do source do run-suite.sh
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091,SC2317
RUN_SUITE_SOURCE_ONLY=1 source "$E2E_ROOT/scripts/run-suite.sh"

fails=0
check() { # <descrição> <esperado> <obtido>
  if [[ "$2" == "$3" ]]; then
    echo "ok   $1 ($3)"
  else
    echo "FAIL $1: esperado '$2', obtido '$3'"
    fails=$((fails + 1))
  fi
}

# Suíte default do run-suite.sh (70 flows: base já inclui legib).
declare -a DEFAULT_GROUPS=(base A B C D E F cnpj cat ocom ocomoff G)
expand_groups "${DEFAULT_GROUPS[@]}"
declare -a LPT_GROUPS_LIST=("${EXPANDED[@]}")

# Inventário de flows do default, para comparar com o que cada worker recebeu.
declare -A DEFAULT_FLOWS=()
default_flow_count=0
for g in "${LPT_GROUPS_LIST[@]}"; do
  for f in $(group_flows "$g"); do
    DEFAULT_FLOWS[$f]=1
    default_flow_count=$((default_flow_count + 1))
  done
done
check "flows do default sem duplicação" "$default_flow_count" "${#DEFAULT_FLOWS[@]}"
check "flows do default" "70" "$default_flow_count"

# Todo flow citado por um grupo existe (as metades A1/A2 e D1/D2 são listas à mão).
missing=0
for g in "${LPT_GROUPS_LIST[@]}"; do
  for f in $(group_flows "$g"); do
    [[ -f "$E2E_ROOT/flows/$f" || -f "$E2E_ROOT/flows/faults/$f" ]] || { echo "FAIL flow inexistente em $g: $f"; missing=$((missing + 1)); }
  done
done
check "flows dos grupos existem em flows/" "0" "$missing"

# Aliases: A = A1+A2 e D = D1+D2 (retrocompatibilidade da CLI em --jobs 1).
check "alias A cobre A1+A2" "$(group_flows A | wc -w)" \
  "$(( $(group_flows A1 | wc -w) + $(group_flows A2 | wc -w) ))"
check "alias D cobre D1+D2" "$(group_flows D | wc -w)" \
  "$(( $(group_flows D1 | wc -w) + $(group_flows D2 | wc -w) ))"
check "lote A tem 15 flows" "15" "$(group_flows A | wc -w)"
check "lote D tem 13 flows" "13" "$(group_flows D | wc -w)"
overlap() { # <grupoA> <grupoB> -> quantos flows aparecem nos dois
  local -A seen=()
  local f n=0
  for f in $(group_flows "$1"); do seen[$f]=1; done
  for f in $(group_flows "$2"); do (( ${seen[$f]:-0} == 1 )) && n=$((n + 1)); done
  echo "$n"
}
check "D1 e D2 não repetem flow" "0" "$(overlap D1 D2)"
check "A1 e A2 não repetem flow" "0" "$(overlap A1 A2)"

# legib absorvido por base: rodar `base legib` não duplica o flow do legib.
expand_groups base legib
check "base+legib não duplica" "base" "${EXPANDED[*]}"
for f in "${LEGIB_FLOWS[@]}"; do
  check "legib ($f) roda dentro de base" "1" "$(group_flows base | tr ' ' '\n' | grep -cx "$f")"
done

# Escalonamento: jobs 1..4, tudo coberto, nada repetido, G por último e < 15%.

# Worker e posição do `ocom` na distribuição atual: "<worker> <1 se é o último|0>".
ocom_position() {
  local k g last
  for ((k = 1; k <= ${LPT_JOBS:-1}; k++)); do
    [[ -n "${LPT_W[$k]:-}" ]] || continue
    last="${LPT_W[$k]##* }"
    for g in ${LPT_W[$k]}; do
      if [[ "$g" == "ocom" ]]; then
        [[ "$last" == "ocom" ]] && echo "$k 1" || echo "$k 0"
        return
      fi
    done
  done
  echo "0 1"
}

# 1 se algum worker roda `ocomoff` DEPOIS do `ocom` (proibido: o teardown do `ocom` num
# worker efêmero não devolve a API ao noop e o `ocomoff` precisa dela em noop), 0 se ok.
ocomoff_after_ocom() {
  local k g i p_off p_com bad=0
  for ((k = 1; k <= ${LPT_JOBS:-1}; k++)); do
    p_off=0; p_com=0; i=0
    for g in ${LPT_W[$k]:-}; do
      i=$((i + 1))
      [[ "$g" == "ocomoff" ]] && p_off=$i
      [[ "$g" == "ocom" ]] && p_com=$i
    done
    (( p_off > 0 && p_com > 0 && p_off > p_com )) && bad=1
  done
  echo "$bad"
}

for jobs in 1 2 3 4; do
  echo "-- --jobs $jobs"
  lpt_schedule "$jobs" "${LPT_GROUPS_LIST[@]}"
  assigned=""
  for ((k = 1; k <= jobs; k++)); do
    assigned+="${LPT_W[$k]} "
  done
  # Sem omissão/duplicação de grupo.
  check "jobs=$jobs grupos distintos" "${#LPT_GROUPS_LIST[@]}" \
    "$(printf '%s\n' $assigned | sort -u | grep -c .)"
  check "jobs=$jobs todos os grupos" "$(printf '%s\n' "${LPT_GROUPS_LIST[@]}" | sort | tr '\n' ' ')" \
    "$(printf '%s\n' $assigned | sort | tr '\n' ' ')"
  # Cobertura de flows: a união das listas de cada worker é o inventário default.
  declare -A got=()
  dups=0
  for ((k = 1; k <= jobs; k++)); do
    for g in ${LPT_W[$k]}; do
      for f in $(group_flows "$g"); do
        [[ -n "${got[$f]:-}" ]] && dups=$((dups + 1))
        got[$f]=1
      done
    done
  done
  check "jobs=$jobs flows distintos" "$default_flow_count" "${#got[@]}"
  check "jobs=$jobs sem flow repetido" "0" "$dups"
  # G no fim da lista do worker que o recebeu (faults do proxy isolados no worker):
  # só o `ocom` pode vir depois dele (WORKS-69).
  g_ok=1
  for ((k = 1; k <= jobs; k++)); do
    case " ${LPT_W[$k]} " in
      *" G "*)
        after_g="$(sed -e 's/.* G //' <<<" ${LPT_W[$k]} " | xargs)"
        [[ -z "$after_g" || "$after_g" == "ocom" ]] || g_ok=0
        ;;
    esac
  done
  check "jobs=$jobs G por último (só o ocom depois)" "1" "$g_ok"

  # WORKS-69: `ocom` é sempre o ÚLTIMO grupo do worker dele (o teardown dele pode deixar
  # a API com WAHA até o worker ser derrubado: nada pode rodar depois).
  read -r ocom_worker ocom_last < <(ocom_position)
  check "jobs=$jobs ocom por último no worker" "1" "$ocom_last"
  check "jobs=$jobs ocomoff nunca depois do ocom" "0" "$(ocomoff_after_ocom)"
  # Com 2+ workers ativos o `ocom` sai do w1 (persistente: a suíte nunca o derruba, então
  # lá o reboot de restauração da API é obrigatório e o skip nunca vale).
  active_n=0
  for ((k = 1; k <= jobs; k++)); do
    [[ -n "${LPT_W[$k]}" ]] && active_n=$((active_n + 1))
  done
  if (( active_n >= 2 )); then
    [[ "$ocom_worker" == "1" ]] && ocom_on_w1=0 || ocom_on_w1=1
  else
    ocom_on_w1=1   # um worker só: não existe worker efêmero para derrubar
  fi
  check "jobs=$jobs ocom em worker efêmero (k>=2) ou worker único" "1" "$ocom_on_w1"
  [[ "$ocom_worker" == "0" ]] || \
    printf '     ocom no w%s (efêmero=%s)\n' "$ocom_worker" "$(( ocom_worker >= 2 ))"

  # Desbalanceamento estimado (carga máxima - mínima) / carga máxima < 15%.
  pct="$(lpt_imbalance_pct)"
  if (( pct < 15 )); then
    echo "ok   jobs=$jobs desbalanceamento ${pct}% < 15%"
  else
    echo "FAIL jobs=$jobs desbalanceamento ${pct}% >= 15%"
    fails=$((fails + 1))
  fi
  for ((k = 1; k <= jobs; k++)); do
    printf '     w%s carga=%ss grupos=(%s)\n' "$k" "${LPT_LOAD[$k]:-0}" "${LPT_W[$k]:-}"
  done
done

# Peso é tempo estimado em segundos: todo grupo default tem peso > 0.
for g in "${LPT_GROUPS_LIST[@]}"; do
  if (( $(group_weight "$g") <= 0 )); then
    echo "FAIL grupo $g sem peso estimado"
    fails=$((fails + 1))
  fi
done
echo "ok   todos os grupos têm peso estimado"

# WORKS-69: casos de borda do `ocom` no escalonador.
# (a) `ocom` sozinho com --jobs 2: só um worker ativo, nada sobe/derruba -> fica no w1 e o
#     teardown dele continua completo (sem skip).
lpt_schedule 2 ocom
check "só ocom/2 workers: único worker ativo" "1" \
  "$(for k in 1 2; do [[ -n "${LPT_W[$k]}" ]] && echo x; done | grep -c x)"
check "só ocom/2 workers: ocom no w1 (nenhum worker efêmero)" "ocom" "${LPT_W[1]:-}"
check "só ocom/2 workers: w2 vazio" "" "${LPT_W[2]:-}"

# (b) dois grupos que se completam: com 2 workers ativos o `ocom` sai do w1 mesmo quando o
#     LPT guloso o colocaria lá (peso maior).
lpt_schedule 3 ocom base
check "ocom+base/3 workers: ocom fora do w1" "ocom" "${LPT_W[2]:-}"
check "ocom+base/3 workers: base no w1" "base" "${LPT_W[1]:-}"

# (d) `ocom` e `ocomoff` com --jobs 2: como o `ocom` é sempre o último e (com 2 workers
#     ativos) sai do w1, o `ocomoff` nunca roda depois dele (API em noop garantido).
lpt_schedule 2 ocom ocomoff
check "ocom+ocomoff/2 workers: ocomoff nunca depois do ocom" "0" "$(ocomoff_after_ocom)"
read -r ocom_w ocom_last < <(ocom_position)
check "ocom+ocomoff/2 workers: ocom por último e fora do w1" "2 1" "$ocom_w $ocom_last"

# Decisão de pular o reboot de restauração da API no down do `ocom` (run-suite.sh):
# só com o `ocom` como ÚLTIMO grupo da fila E o worker efêmero (E2E_SUITE_WORKER_EPHEMERAL,
# ligado pelo orquestrador só para k>=2 subido e derrubado por esta execução).
skip_ok() { ocom_skip_teardown_reboot ocom && echo 1 || echo 0; }
SELECTED=(base ocom)
E2E_SUITE_WORKER_EPHEMERAL=1
check "worker efêmero + ocom último: pula o reboot de restauração" "1" "$(skip_ok)"
SELECTED=(ocom ocomoff)
check "grupo depois do ocom: não pula o reboot" "0" "$(skip_ok)"
SELECTED=(base ocom)
E2E_SUITE_WORKER_EPHEMERAL=0
check "worker reutilizado (w1/--keep-workers): não pula" "0" "$(skip_ok)"
unset E2E_SUITE_WORKER_EPHEMERAL
check "--jobs 1 avulso (sem worker efêmero): não pula" "0" "$(skip_ok)"

if (( fails > 0 )); then
  echo "test-lpt.sh FAILED ($fails)"
  exit 1
fi
echo "test-lpt.sh OK"
