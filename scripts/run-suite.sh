#!/usr/bin/env bash
# Executa a suíte E2E completa (ou grupos específicos) em lotes com cenário isolado.
#
# Pré-requisito: db-up, api-start, proxy-start e web-start já no ar.
# Uso:
#   bash e2e-maestro/scripts/run-suite.sh                    # roda base + A..G + cnpj + cat + ocom + ocomoff (linha 4)
#   bash e2e-maestro/scripts/run-suite.sh base A F           # roda apenas os grupos escolhidos
#   bash e2e-maestro/scripts/run-suite.sh smoke              # sanidade rápida (5 flows); fora do default
#   bash e2e-maestro/scripts/run-suite.sh --list             # lista grupos disponíveis
#   bash e2e-maestro/scripts/run-suite.sh ocom               # operação comercial da OS (WORKS-17)
#   bash e2e-maestro/scripts/run-suite.sh f2                 # fotos da OS no desktop (F2/WORKS-118)
#   bash e2e-maestro/scripts/run-suite.sh --jobs 2           # suíte completa em 2 workers paralelos
#   bash e2e-maestro/scripts/run-suite.sh --jobs 3 A D F     # grupos escolhidos em até 3 workers
#   bash e2e-maestro/scripts/run-suite.sh --dry-run --jobs 3 # imprime a distribuição LPT sem rodar nada
#   bash e2e-maestro/scripts/run-suite.sh --jobs 2 --ref feature/x A F  # API de todos na ref
#
# --ref <ref> (fallback: E2E_API_REF; a flag vence): garante a matriz inteira na mesma
# ref da API. Valida a ref antes de subir qualquer coisa; repassa `--ref` ao
# workers-up.sh (workers que este comando subir usam `api-start.sh --ref <ref>`); recusa
# (exit != 0, sem rodar flows) se o w1 ou um worker já de pé roda outra ref ou sem ref.
# O w1 nunca é subido/derrubado aqui: suba-o com `api-start.sh --ref <ref>`. Em --jobs 1
# confere a stack do ambiente atual.
# --front-ref <ref> (fallback: E2E_FRONT_REF): mesma semântica para o front
# (web-start.sh --ref). Em --jobs N>=2 o workers-up.sh também compara a versão do
# Flyway dos workers com a do w1 e aborta antes do primeiro flow se divergir.
#
# --jobs N (1..6, default 1 = comportamento sequencial de sempre):
#   - garante os workers 2..N no ar via workers-up.sh (stacks isoladas: DB/portas/.runs/w<k>);
#     no modo portless (default) cada stack ganha portas efêmeras e uma rota própria
#     (https://w<k>-web.<sessão>.localhost), então N pode passar de 3 sem colisão;
#     workers que ESTE comando subiu são derrubados no EXIT, salvo E2E_KEEP_WORKERS=1
#     (ou --keep-workers). Workers que já estavam saudáveis nunca são derrubados;
#   - distribui os grupos por LPT dinâmico (Largest Processing Time): ordena os grupos
#     selecionados por peso decrescente e dá cada um ao worker de menor carga acumulada,
#     seguido de um refinamento por movimentos/trocas entre pares (ver lpt_schedule);
#   - G (faults do proxy) é agendado pelo LPT como qualquer grupo, no proxy daquele
#     worker (nada em G fixa a porta :8086). Dentro do worker ele roda por último —
#     exceto o `ocom`, que é sempre o último da fila (WORKS-69);
#   - `ocom` (Fake WAHA) é sempre o ÚLTIMO grupo do worker que o recebe e, com 2+ workers
#     ativos, nunca cai no w1 (o único que a suíte não derruba). Num worker efêmero
#     (k>=2 que esta execução subiu e derruba no EXIT) o teardown do `ocom` pula o reboot
#     que devolveria a API ao noop (E2E_WAHA_SKIP_TEARDOWN_REBOOT=1: 1 boot a menos); em
#     qualquer outro caso o reboot de restauração é obrigatório;
#   - log por worker em .runs/suite-w<k>.log; resumo consolidado lê os grupos-*.tsv de
#     cada worker e o total de falhas (exit) soma as falhas de todos.
#
# --dry-run: imprime a distribuição (grupos, carga estimada e desbalanceamento) e sai,
# sem tocar na stack; é o caminho para conferir o escalonador antes de rodar a suíte.
#
# Grupos fatiados: `A` (15 flows) roda como A1+A2 e `D` (13 flows) como D1+D2 em
# --jobs N>=2 (metades independentes: cada uma refaz o seed/cenário do lote). Em
# --jobs 1 os aliases A e D rodam o lote inteiro como um batch único. `legib` foi
# absorvido por `base` (mesmo seed `none`): o default não o repete e passar
# `base legib` junto não duplica (aviso e legib é ignorado).
#
# Orçamento por flow: ao final, o resumo emite `WARN: flows acima do orçamento (30s)`
# para os flows cuja duração medida passou de E2E_FLOW_WARN_SECONDS (default 30).
# É só aviso: não muda o exit code.

# Falhas conhecidas (quarentena): flows listados em flows/known-failures.tsv (flow,
# motivo, WORKS-id, expira YYYY-MM-DD; entrada vencida não vale) que falharem saem
# como KNOWN no resumo, separados das NOVA. O exit conta só as NOVA.
#
# --rerun-failed <suite-result-*.tsv...> roda de novo só os grupos com falha NOVA
# gravados nesses arquivos (um por worker ou o consolidado -all). O resumo de toda
# suíte com grupo vermelho imprime esse comando pronto.
#
# Grupos disponíveis: base, A1, A2, B, C, D1, D2, E, F, G, cnpj, cat, f2, ocom, ocomoff, smoke
# Aliases: A (= A1 A2), D (= D1 D2) e legib (já roda dentro de base; avulso ainda roda).
# `smoke` fica fora do default (SELECTED abaixo) de propósito: são flows já cobertos
# pelos lotes A/C/F/cnpj e rodá-lo junto duplicaria cada um deles.
# Os smokes onda2_* ficam fora do `base`: os lotes A–F cobrem o mesmo (U1–U5 do
# planos/anexos/ONDA2_MAPA_SLICES_E2E.md); continuam no config.yaml para rodar avulsos.
# (auth/sad_auth_setup exige web-start.sh --no-dev-key e continua rodando isolado).
set -uo pipefail
E2E_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

BASE_FLOWS=(
  smoke_customers.yaml
  edge_customer_legacy_empty.yaml
  sad_customer_register_validation.yaml
  onda2_customer_notes.yaml
)

# Lote A (Nova OS) fatiado em duas metades independentes (WORKS-64). Cada metade
# refaz `db-seed --reset` + `onda2_lote_a.sh`, então nada passa de A1 para A2: os
# flows só consomem a massa do cenário (CARLA/DIEGO/ELISA/FABIO/GABI/TALES) e nenhum
# depende do que outro gravou. Cargas medidas (.runs/suite-jobs-*.tsv): A1=127 s,
# A2=127 s; a ordem original do lote é preservada dentro de cada metade.
LOTE_A1_FLOWS=(
  f24_new_order_select_only.yaml
  f24_new_order_atomic.yaml
  f24_new_order_search_by_ap.yaml
  f24_new_order_search_not_found.yaml
  f24_device_disposed.yaml
  f24_revision_expired_confirm.yaml
  f24_customer_register_secondary_phones.yaml
  f29_new_order_back_discard.yaml
)

LOTE_A2_FLOWS=(
  f24_new_order_search_by_os.yaml
  f24_new_order_search_by_customer.yaml
  f24_device_has_open_order.yaml
  f24_clone_device.yaml
  f24_new_order_revision_in_warranty.yaml
  f24_new_order_customer_secondary_phones.yaml
  f24_new_order_accessories.yaml
)

# Alias retrocompatível: `A` na CLI = lote inteiro (batch único em --jobs 1).
LOTE_A_FLOWS=("${LOTE_A1_FLOWS[@]}" "${LOTE_A2_FLOWS[@]}")

LOTE_B_FLOWS=(
  f24_revision_mark_with_payments_409.yaml
  f24_revision_no_payment.yaml
  f24_revision_unmark_keeps_origin.yaml
  f24_revision_mark_later_expired.yaml
)

LOTE_C_FLOWS=(
  f24_deliver_confirm_warranty.yaml
  f24_deliver_cancel.yaml
  f24_warranty_cleared_on_reject.yaml
  f24_warranty_restore_from_not_approved.yaml
  f24_warranty_edit_lock.yaml
  f24_device_warranty_last_delivered.yaml
)

# Lote D (OS encerradas/pagamentos/datas/contatos) fatiado em duas metades
# independentes (WORKS-64), mesmo critério do lote A: cada metade refaz
# `db-seed --reset` + `onda2_lote_d.sh` e os flows só usam a massa do cenário
# (ANA/CARLA/IARA/JOANA/DIEGO/EDU/FLAVIA/GABRIEL/HELENA). Cargas medidas:
# D1=99 s, D2=103 s; ordem original preservada dentro de cada metade.
LOTE_D1_FLOWS=(
  f24_closed_order_readonly.yaml
  f24_closed_payment_add.yaml
  f24_closed_contacts.yaml
  f24_dates_open_order.yaml
  f24_undo_close_disposed.yaml
  f24_order_accessories_edit.yaml
)

LOTE_D2_FLOWS=(
  f24_new_order_from_delivered.yaml
  f24_closed_order_disposed.yaml
  f24_closed_payments.yaml
  f24_contact_to_delivered.yaml
  f24_departure_fix_closed.yaml
  f24_undo_close_restores_status.yaml
  f24_undo_close_hidden_subsequent.yaml
)

# Alias retrocompatível: `D` na CLI = lote inteiro (batch único em --jobs 1).
LOTE_D_FLOWS=("${LOTE_D1_FLOWS[@]}" "${LOTE_D2_FLOWS[@]}")

LOTE_E_FLOWS=(
  f24_device_open_order_and_disposed.yaml
  f24_duplicate_physical_device.yaml
  f24_edit_device_multi_orders.yaml
  f24_merge_customer_sheet.yaml
  f24_merge_overlap_409.yaml
  f24_duplicates_not_suggested.yaml
  f24_duplicates_skip.yaml
)

LOTE_F_FLOWS=(
  f24_dashboard_revision_card.yaml
  f24_orders_filters.yaml
  f24_orders_search_ap_os.yaml
  f24_orders_infinite_scroll.yaml
  f24_new_order_from_customer_detail.yaml
  f24_customers_list_badges.yaml
)

CNPJ_FLOWS=(
  f25_customer_cnpj.yaml
  f25_customer_gender_sheet.yaml
)

# Prevenção de duplicatas no catálogo (WORKS-78): aviso de parecidos, modelo usado em
# outro tipo e atalhos "Sem marca"/"Sem modelo" na nova OS.
CAT_FLOWS=(
  f28_catalog_similar_use_existing.yaml
  f28_catalog_similar_create_anyway.yaml
  f28_catalog_model_other_type.yaml
  f28_catalog_no_brand_no_model.yaml
)

# Módulo fotos da OS (F2/WORKS-118): galeria no desktop com massa criada pela API
# (intenção -> PUT na URL assinada -> confirmação) e o gateway S3 do harness.
F2_FLOWS=(
  f2_order_photos_gallery.yaml
)

# Módulo operação comercial da OS (WORKS-17): alertas da Home, ciclo médio,
# atalhos wa.me/registro assistido e templates/notificações automáticas.
OCOM_FLOWS=(
  f26_home_alertas_operacionais.yaml
  f26_referencia_prazo_ciclo_medio.yaml
  f26_whatsapp_registro_assistido.yaml
  f26_templates_notificacoes.yaml
)

# Mesmo cenário, WhatsApp desconectado (provider noop): avisos e bloqueios de envio.
OCOMOFF_FLOWS=(
  f26_templates_bloqueados.yaml
)

# Legibilidade (WORKS-54..57): seletor de tamanho da fonte em Configurações.
# Independe de massa específica: roda sobre o seed base (`none`), como `base` —
# por isso foi absorvido por `base` (WORKS-64) e o default não o repete.
LEGIB_FLOWS=(
  f27_tamanho_fonte_configuracoes.yaml
)

# Smoke de sanidade (T5.1): poucos flows de alta cobertura, agrupados por lote em
# `<cenario.sh>:<flow>` — cada flow exige o cenário do grupo onde ele já vive.
SMOKE_BATCHES=(
  "none:smoke_customers.yaml"
  "onda2_lote_a.sh:f24_new_order_atomic.yaml"
  "onda2_lote_c.sh:f24_deliver_confirm_warranty.yaml"
  "onda2_lote_f.sh:f24_orders_search_ap_os.yaml"
  "w2f2_cnpj.sh:f25_customer_cnpj.yaml"
)

# Nome do grupos-<nome>.tsv gravado por run-flows.sh para cada grupo da suíte.
group_tsv_names() {
  local g
  case "$1" in
    base) echo base ;;
    A|a) echo lote_a ;;
    A1|a1) echo lote_a1 ;;
    A2|a2) echo lote_a2 ;;
    B|b) echo lote_b ;;
    C|c) echo lote_c ;;
    D|d) echo lote_d ;;
    D1|d1) echo lote_d1 ;;
    D2|d2) echo lote_d2 ;;
    E|e) echo lote_e ;;
    F|f) echo lote_f ;;
    cnpj|CNPJ) echo cnpj ;;
    cat|CAT) echo cat ;;
    f2|F2) echo f2 ;;
    ocom|OCOM) echo ocom ;;
    ocomoff|OCOMOFF) echo ocomoff ;;
    legib|LEGIB) echo legib ;;
    smoke)
      for g in "${SMOKE_BATCHES[@]}"; do g="${g#*:}"; echo "smoke_${g%.yaml}"; done ;;
  esac
}

# Flows de cada grupo (o G entra com os faults). Usado por --dry-run/test-lpt.sh
# para conferir cobertura sem duplicação; a lista de execução real continua em run_group.
group_flows() {
  case "$1" in
    base) echo "${BASE_FLOWS[@]}" "${LEGIB_FLOWS[@]}" ;;
    A|a) echo "${LOTE_A_FLOWS[@]}" ;;
    A1|a1) echo "${LOTE_A1_FLOWS[@]}" ;;
    A2|a2) echo "${LOTE_A2_FLOWS[@]}" ;;
    B|b) echo "${LOTE_B_FLOWS[@]}" ;;
    C|c) echo "${LOTE_C_FLOWS[@]}" ;;
    D|d) echo "${LOTE_D_FLOWS[@]}" ;;
    D1|d1) echo "${LOTE_D1_FLOWS[@]}" ;;
    D2|d2) echo "${LOTE_D2_FLOWS[@]}" ;;
    E|e) echo "${LOTE_E_FLOWS[@]}" ;;
    F|f) echo "${LOTE_F_FLOWS[@]}" ;;
    cnpj|CNPJ) echo "${CNPJ_FLOWS[@]}" ;;
    cat|CAT) echo "${CAT_FLOWS[@]}" ;;
    f2|F2) echo "${F2_FLOWS[@]}" ;;
    ocom|OCOM) echo "${OCOM_FLOWS[@]}" ;;
    ocomoff|OCOMOFF) echo "${OCOMOFF_FLOWS[@]}" ;;
    legib|LEGIB) echo "${LEGIB_FLOWS[@]}" ;;
    G|g) echo sad_proxy_502_boot.yaml f24_new_order_atomic_502.yaml f24_merge_502.yaml ;;
    smoke)
      for g in "${SMOKE_BATCHES[@]}"; do echo "${g#*:}"; done ;;
  esac
}

# --- Escalonador LPT (Largest Processing Time) -------------------------------------
# Peso estimado de cada grupo em SEGUNDOS: soma das durações medidas dos flows
# (.runs/suite-jobs-*.tsv, execução de referência com maestro-fork) + ~10 s do
# `db-seed --reset`/cenário que todo grupo paga. Casos especiais:
#   ocom     = flows (86 s) + os 2 reboots da API do waha-group.sh (~44 s)
#   base     = flows do base (61 s) + legib (f27 ~25 s) + setup
#   G        = 3 faults do proxy (nenhum flow, cada um com o seu seed)
#   ocomoff  = f26_templates_bloqueados (1 flow) + setup
# Ajuste estes números quando as medições mudarem (doc: docs/suite-paralela.md).
group_weight() {
  case "$1" in
    F|f) echo 151 ;;
    E|e) echo 140 ;;
    A|a) echo 274 ;;   # A = A1+A2 (só aparece sem expansão, ex.: --jobs 1)
    A1|a1) echo 137 ;;
    A2|a2) echo 137 ;;
    ocom|OCOM) echo 130 ;;
    D|d) echo 222 ;;   # D = D1+D2
    D2|d2) echo 113 ;;
    D1|d1) echo 109 ;;
    base) echo 96 ;;
    G|g) echo 95 ;;
    cnpj|CNPJ) echo 90 ;;
    cat|CAT) echo 80 ;;
    f2|F2) echo 40 ;;  # 1 flow (13 s) + seed/cenário
    C|c) echo 73 ;;
    B|b) echo 47 ;;
    ocomoff|OCOMOFF) echo 30 ;;
    legib|LEGIB) echo 35 ;;  # avulso (dentro do base já conta nele)
    *) echo 5 ;;
  esac
}

# Expande os aliases dos grupos fatiados/absorvidos (retrocompatibilidade da CLI):
#   A -> A1 A2, D -> D1 D2; `legib` quando junto de `base` é ignorado (já roda nele).
# Preenche EXPANDED (não usar GROUPS: é variável especial do bash).
expand_groups() {
  local g have_base=0 have_legib=0
  EXPANDED=()
  for g in "$@"; do
    case "$g" in
      base) have_base=1 ;;
      legib|LEGIB) have_legib=1 ;;
    esac
  done
  for g in "$@"; do
    case "$g" in
      A|a) EXPANDED+=(A1 A2) ;;
      D|d) EXPANDED+=(D1 D2) ;;
      legib|LEGIB)
        (( have_base == 1 && have_legib == 1 )) || EXPANDED+=("$g") ;;
      *) EXPANDED+=("$g") ;;
    esac
  done
  if (( have_base == 1 && have_legib == 1 )); then
    echo "[suite] legib já roda dentro de base (mesmo seed); ignorando o grupo legib." >&2
  fi
}

# WORKS-69: o `down` do grupo `ocom` só pode pular o reboot que devolve a API ao noop
# quando NADA mais vai rodar naquele ambiente: o grupo é o ÚLTIMO da fila deste worker E
# o worker é efêmero (k>=2 que esta execução subiu e derruba no EXIT, sem --keep-workers).
# O orquestrador paralelo traduz isso em E2E_SUITE_WORKER_EPHEMERAL=1 para o filho; em
# --jobs 1 avulso a variável não existe e o teardown é sempre o completo.
ocom_skip_teardown_reboot() { # <grupo>
  [[ "${E2E_SUITE_WORKER_EPHEMERAL:-0}" == "1" ]] || return 1
  [[ "${SELECTED[${#SELECTED[@]}-1]:-}" == "$1" ]]
}

# Distribui os grupos entre <jobs> workers: LPT puro (ordena por peso decrescente e
# entrega cada grupo ao worker de menor carga) + refinamento por movimentos e trocas
# entre pares de workers, aceitando só o que reduz makespan (e, no empate, o spread).
# Preenche LPT_JOBS, LPT_W[k] (grupos de cada worker) e LPT_LOAD[k] (carga estimada).
# Ordem dentro do worker: `ocom` por ÚLTIMO (só ele liga o Fake WAHA e, num worker
# efêmero, o teardown não devolve a API ao noop — nada pode rodar depois dele), com `G`
# (faults do proxy) imediatamente antes; o resto em ordem decrescente de peso. Com 2+
# workers ativos o `ocom` também sai do w1 (o único que a suíte nunca derruba).
lpt_schedule() {
  local jobs="$1"; shift
  local -a groups=("$@") load=()
  local -A gw=() asg=()
  local g k best i h iter improved ocom="" active_n=0
  local cur_mk cur_sp best_mk best_sp bi bk bg bh nm ns
  local -a sorted=()

  # Nomes normalizados: a CLI aceita `ocom`/`OCOM` e `G`/`g`.
  _lpt_is_ocom() { [[ "${1,,}" == ocom ]]; }
  _lpt_is_g() { [[ "${1,,}" == g ]]; }

  for g in "${groups[@]}"; do gw[$g]=$(group_weight "$g"); done
  for ((k = 1; k <= jobs; k++)); do load[k]=0; done
  mapfile -t sorted < <(for g in "${groups[@]}"; do
    printf '%s\t%s\n' "${gw[$g]}" "$g"
  done | sort -t$'\t' -k1,1nr -k2,2 | cut -f2)

  # 1) LPT guloso: cada grupo no worker de menor carga (empate -> menor k).
  for g in "${sorted[@]}"; do
    best=1
    for ((k = 2; k <= jobs; k++)); do
      (( load[k] < load[best] )) && best=$k
    done
    asg[$g]=$best
    load[best]=$(( load[best] + gw[$g] ))
  done

  # Helpers abaixo leem as variáveis locais do chamador (escopo dinâmico do bash):
  # makespan/spread (span) e avaliação de um candidato (load_of) sem tocar em load[].
  _lpt_span() {
    local k m=0 n=9999999
    for ((k = 1; k <= jobs; k++)); do
      (( load[k] > m )) && m=${load[k]}
      (( load[k] < n )) && n=${load[k]}
    done
    printf '%s %s\n' "$m" "$(( m - n ))"
  }
  _lpt_load_of() {
    local k gr m=0 n=9999999
    local -a l=()
    for ((k = 1; k <= jobs; k++)); do l[k]=0; done
    for gr in "${groups[@]}"; do
      k=${asg[$gr]}
      l[k]=$(( l[k] + gw[$gr] ))
    done
    for ((k = 1; k <= jobs; k++)); do
      (( l[k] > m )) && m=${l[k]}
      (( l[k] < n )) && n=${l[k]}
    done
    printf '%s %s\n' "$m" "$(( m - n ))"
  }

  # 2) Refinamento local: movimentos e trocas entre pares, só se melhorarem (custo =
  #    makespan*1000 + spread; determinístico e limitado a 100 passos).
  read -r cur_mk cur_sp < <(_lpt_span)
  for ((iter = 0; iter < 100; iter++)); do
    best_mk=$cur_mk; best_sp=$cur_sp; bi=0; bk=0; bg=""; bh=""; improved=0
    for ((i = 1; i <= jobs; i++)); do
      for ((k = i + 1; k <= jobs; k++)); do
        for g in "${groups[@]}"; do
          # move g entre os dois workers
          if (( ${asg[$g]} == i )); then
            asg[$g]=$k
            read -r nm ns < <(_lpt_load_of)
            (( nm * 1000 + ns < best_mk * 1000 + best_sp )) && \
              { best_mk=$nm; best_sp=$ns; bi=$i; bk=$k; bg="m:$g"; bh=""; improved=1; }
            asg[$g]=$i
          elif (( ${asg[$g]} == k )); then
            asg[$g]=$i
            read -r nm ns < <(_lpt_load_of)
            (( nm * 1000 + ns < best_mk * 1000 + best_sp )) && \
              { best_mk=$nm; best_sp=$ns; bi=$k; bk=$i; bg="m:$g"; bh=""; improved=1; }
            asg[$g]=$k
          fi
        done
        for g in "${groups[@]}"; do
          (( ${asg[$g]} == i )) || continue
          for h in "${groups[@]}"; do
            (( ${asg[$h]} == k )) || continue
            asg[$g]=$k; asg[$h]=$i
            read -r nm ns < <(_lpt_load_of)
            if (( nm * 1000 + ns < best_mk * 1000 + best_sp )); then
              best_mk=$nm; best_sp=$ns; bi=$i; bk=$k; bg="s:$g"; bh="$h"; improved=1
            fi
            asg[$g]=$i; asg[$h]=$k
          done
        done
      done
    done
    (( improved == 1 )) || break
    case "$bg" in
      m:*) asg[${bg#m:}]=$bk ;;
      s:*)
        asg[${bg#s:}]=$bk
        asg[$bh]=$bi
        ;;
    esac
    load=()
    for ((k = 1; k <= jobs; k++)); do load[k]=0; done
    for g in "${groups[@]}"; do
      k=${asg[$g]}
      load[k]=$(( load[k] + gw[$g] ))
    done
    read -r cur_mk cur_sp < <(_lpt_span)
  done

  # 2b) `ocom` em worker efêmero (WORKS-69). O w1 é o único worker que a suíte nunca
  #     derruba (e pode estar no ar há dias): com 2+ workers ativos o `ocom` sai do w1,
  #     via o movimento ou a troca que minimize makespan+spread. Com um único worker
  #     ativo nada muda: não existe worker efêmero para derrubar e o `ocom` roda no fim
  #     da fila do próprio w1 (teardown completo, com reboot de restauração).
  for g in "${groups[@]}"; do _lpt_is_ocom "$g" && ocom="$g"; done
  if [[ -n "$ocom" && "$jobs" -ge 2 ]]; then
    for ((k = 1; k <= jobs; k++)); do
      for g in "${groups[@]}"; do
        (( ${asg[$g]} == k )) && { active_n=$((active_n + 1)); break; }
      done
    done
    if (( active_n >= 2 && ${asg[$ocom]} == 1 )); then
      best_mk=999999999; best_sp=999999999; bg=""
      for ((k = 2; k <= jobs; k++)); do
        asg[$ocom]=$k
        read -r nm ns < <(_lpt_load_of)
        (( nm * 1000 + ns < best_mk * 1000 + best_sp )) && { best_mk=$nm; best_sp=$ns; bg="m:$k"; }
        for g in "${groups[@]}"; do
          (( ${asg[$g]} == k )) || continue
          [[ "$g" == "$ocom" ]] && continue
          asg[$ocom]=$k; asg[$g]=1
          read -r nm ns < <(_lpt_load_of)
          if (( nm * 1000 + ns < best_mk * 1000 + best_sp )); then
            best_mk=$nm; best_sp=$ns; bg="s:$k:$g"
          fi
          asg[$ocom]=1; asg[$g]=$k
        done
        asg[$ocom]=1
      done
      case "$bg" in
        m:*) asg[$ocom]="${bg#m:}" ;;
        s:*) h="${bg#s:}"; asg[$ocom]="${h%%:*}"; asg[${h#*:}]=1 ;;
      esac
      [[ -n "$bg" ]] && \
        echo "[suite] ocom alocado no w${asg[$ocom]} (worker efêmero: o w1 não é derrubado pela suíte)." >&2
    fi
  fi

  # 3) Listas por worker: mais pesado primeiro, `G` e `ocom` no fim (nesta ordem: nada
  #    roda depois do `ocom`, que pode deixar a API com WAHA até o worker ser derrubado).
  LPT_JOBS=$jobs
  LPT_W=()
  LPT_LOAD=()
  for ((k = 1; k <= jobs; k++)); do
    LPT_W[k]=""
    LPT_LOAD[k]=0
    for g in "${sorted[@]}"; do
      (( ${asg[$g]} == k )) || continue
      _lpt_is_g "$g" && continue
      _lpt_is_ocom "$g" && continue
      LPT_W[k]="${LPT_W[k]:-}${LPT_W[k]:+ }$g"
    done
    for g in "${sorted[@]}"; do
      (( ${asg[$g]} == k )) || continue
      _lpt_is_g "$g" || continue
      LPT_W[k]="${LPT_W[k]:-}${LPT_W[k]:+ }$g"
    done
    for g in "${groups[@]}"; do
      (( ${asg[$g]} == k )) || continue
      _lpt_is_ocom "$g" || continue
      LPT_W[k]="${LPT_W[k]:-}${LPT_W[k]:+ }$g"
    done
  done
  for g in "${groups[@]}"; do
    k=${asg[$g]}
    LPT_LOAD[k]=$(( ${LPT_LOAD[$k]:-0} + gw[$g] ))
  done
}

# Desbalanceamento estimado entre workers ativos (carga máxima - mínima) / máxima, em %
# (0 = perfeito; plano com um worker só nunca é desbalanceado).
lpt_imbalance_pct() {
  local k mx=0 mn=9999999 active=0
  for ((k = 1; k <= ${LPT_JOBS:-1}; k++)); do
    [[ -n "${LPT_W[$k]:-}" ]] || continue
    active=$((active + 1))
    (( ${LPT_LOAD[$k]:-0} > mx )) && mx=${LPT_LOAD[$k]:-0}
    (( ${LPT_LOAD[$k]:-0} < mn )) && mn=${LPT_LOAD[$k]:-0}
  done
  (( active > 1 && mx > 0 )) || { echo 0; return; }
  echo $(( (mx - mn) * 100 / mx ))
}

# Plano do escalonador (usado por --dry-run e pelo cabeçalho do modo paralelo).
print_lpt_plan() {
  local k
  for ((k = 1; k <= ${LPT_JOBS:-1}; k++)); do
    [[ -n "${LPT_W[$k]:-}" ]] || continue
    printf '    w%s: %s (carga estimada %ss)\n' "$k" "${LPT_W[$k]}" "${LPT_LOAD[$k]:-0}"
  done
  printf '    desbalanceamento estimado: %s%%\n' "$(lpt_imbalance_pct)"
}

# WARN de flows acima do orçamento por flow (não afeta o exit code). Aceita tanto
# `grupo flow status classe dur` (sequencial) quanto `worker/grupo flow status classe
# dur` (consolidado do paralelo): em ambos o flow é o campo 2 e a duração o campo 5.
warn_slow_flows() {
  local file="$1" budget="${E2E_FLOW_WARN_SECONDS:-30}" slow
  [[ -f "$file" ]] || return 0
  slow="$(awk -F'\t' -v budget="$budget" '
    NF >= 5 && $5 ~ /^[0-9]+(\.[0-9]+)?s$/ && $5 + 0 > budget { print $2 " (" $5 ")" }
  ' "$file" | paste -sd, - | sed 's/,/, /g')"
  if [[ -n "$slow" ]]; then
    echo "  WARN: flows acima do orçamento (${budget}s): $slow"
  fi
}

# --- Falhas conhecidas (flows/known-failures.tsv) ---------------------------------
KNOWN_FILE="${E2E_KNOWN_FAILURES_FILE:-$E2E_ROOT/flows/known-failures.tsv}"
TODAY="$(date +%F)"
KNOWN_FLOWS=()
if [[ -f "$KNOWN_FILE" ]]; then
  # Só entradas não vencidas (expira >= hoje); nome sem diretório nem .yaml.
  # flow e expira com trim (como o check-e2e.sh).
  mapfile -t KNOWN_FLOWS < <(awk -F'\t' -v today="$TODAY" 'NR > 1 { gsub(/^[ \t]+|[ \t]+$/, "", $1); gsub(/^[ \t]+|[ \t]+$/, "", $4) } NR > 1 && $1 != "" && $1 !~ /^#/ && $4 >= today { f = $1; sub(/^.*\//, "", f); sub(/\.yaml$/, "", f); print f }' "$KNOWN_FILE")
fi
is_known() {
  local f
  for f in "${KNOWN_FLOWS[@]}"; do [[ "$f" == "$1" ]] && return 0; done
  return 1
}

# Classifica as falhas do grupo <g> (rc=<rc>) lendo os grupos-*.tsv em <dir>.
# Imprime "<novas> <conhecidas>". run-flows.sh grava linha VERMELHO também para
# SEED_FAIL/SCENARIO_FAIL/FLOW_NOT_FOUND/MAESTRO_FAIL, que nunca são KNOWN. Sem
# nenhuma linha marcada (crash, G sem TSV): rc>=90 (seed/cenário) conta 1 NOVA, senão
# o rc. rc<90 maior que as linhas marcadas soma o excedente como NOVA. Com <out>,
# anexa "g flow status classe dur" (classe OK, NOVA, KNOWN ou OK_KNOWN = flow em
# quarentena que passou).
classify_group() {
  local g="$1" rc="$2" dir="$3" out="${4:-}" nf=0 nk=0 bad=0 name tsv flow status dur cls
  while read -r name; do
    [[ -n "$name" ]] || continue
    tsv="$dir/grupos-$name.tsv"
    [[ -f "$tsv" ]] || continue
    while IFS=$'\t' read -r flow status dur; do
      [[ -n "$flow" ]] || continue
      cls="OK"
      if [[ "$status" != "VERDE" ]]; then
        bad=$((bad + 1))
        if is_known "$flow"; then cls="KNOWN"; nk=$((nk + 1)); else cls="NOVA"; nf=$((nf + 1)); fi
      elif is_known "$flow"; then
        cls="OK_KNOWN"
        echo "[quarentena] $flow passou: remova de known-failures.tsv" >&2
      fi
      [[ -n "$out" ]] && printf '%s\t%s\t%s\t%s\t%s\n' "$g" "$flow" "$status" "$cls" "$dur" >>"$out"
    done <"$tsv"
  done < <(group_tsv_names "$g")
  if (( rc != 0 && bad == 0 )); then
    nf=$(( rc >= 90 ? 1 : rc ))
  elif (( rc > bad && rc < 90 )); then
    nf=$(( nf + rc - bad ))
  fi
  echo "$nf $nk"
}

# Comando pronto para re-rodar só os grupos com falha NOVA.
print_rerun() {
  local file="$1" jobs_arg=""
  (( JOBS > 1 )) && jobs_arg=" --jobs $JOBS"
  echo "  re-rodar só os vermelhos:"
  echo "    bash $E2E_ROOT/scripts/run-suite.sh$jobs_arg${REF_ARGS[*]:+ ${REF_ARGS[*]}} --rerun-failed $file"
}

# Lista os flows NOVA/KNOWN de um arquivo "g flow status classe dur" (prefixo opcional).
print_flow_classes() {
  local file="$1" cls
  for cls in NOVA KNOWN; do
    if awk -F'\t' -v c="$cls" '$4 == c { found = 1 } END { exit !found }' "$file" 2>/dev/null; then
      echo "  flows $cls:"
      awk -F'\t' -v c="$cls" '$4 == c { printf "    - %s/%s (%s, %s)\n", $1, $2, $3, $5 }' "$file"
    fi
  done
  awk -F'\t' '$4 == "OK_KNOWN" { printf "  [quarentena] %s passou: remova de known-failures.tsv\n", $2 }' "$file" 2>/dev/null
}

# Exit limitado a 0..255 (o total de NOVA pode passar disso).
suite_exit() { exit $(( TOTAL_FAILS > 255 ? 255 : TOTAL_FAILS )); }


# `RUN_SUITE_SOURCE_ONLY=1 source run-suite.sh` carrega só as funções acima (teste
# scripts/test-classify.sh), sem parsear argumentos nem rodar nada.
if [[ "${RUN_SUITE_SOURCE_ONLY:-0}" == "1" ]]; then
  # shellcheck disable=SC2317 # exit só quando executado em vez de sourced
  return 0 2>/dev/null || exit 0
fi

if [[ "${1:-}" == "--list" ]]; then
  echo "Grupos: base A1 A2 B C D1 D2 E F G cnpj cat f2 ocom ocomoff smoke"
  echo "Aliases: A (= A1 A2) D (= D1 D2) legib (já roda dentro de base)"
  echo "smoke: ${SMOKE_BATCHES[*]}"
  exit 0
fi

JOBS=1
DRY_RUN=0
KEEP_WORKERS="${E2E_KEEP_WORKERS:-0}"
API_REF="${E2E_API_REF:-}"
FRONT_REF="${E2E_FRONT_REF:-}"
RERUN_FILES=()
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --list)
      echo "Grupos: base A1 A2 B C D1 D2 E F G cnpj cat f2 ocom ocomoff smoke"
      echo "Aliases: A (= A1 A2) D (= D1 D2) legib (já roda dentro de base)"
      echo "smoke: ${SMOKE_BATCHES[*]}"
      exit 0
      ;;
    --dry-run) DRY_RUN=1; shift ;;
    --jobs|-j)
      [[ $# -ge 2 ]] || { echo "--jobs exige um valor (1..6)." >&2; exit 2; }
      JOBS="$2"; shift 2 ;;
    --jobs=*) JOBS="${1#--jobs=}"; shift ;;
    --keep-workers) KEEP_WORKERS=1; shift ;;
    --ref)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      API_REF="$2"; shift 2 ;;
    --ref=*)
      API_REF="${1#--ref=}"
      [[ -n "$API_REF" ]] || { echo "--ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      shift ;;
    --rerun-failed)
      shift
      # Consome os arquivos seguintes (existentes); o resto volta a ser argumento.
      while [[ $# -gt 0 && "$1" != -* && -f "$1" ]]; do RERUN_FILES+=("$1"); shift; done
      (( ${#RERUN_FILES[@]} > 0 )) || { echo "--rerun-failed exige ao menos um suite-result-*.tsv existente." >&2; exit 2; }
      ;;
    --front-ref)
      [[ $# -ge 2 && -n "$2" ]] || { echo "--front-ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      FRONT_REF="$2"; shift 2 ;;
    --front-ref=*)
      FRONT_REF="${1#--front-ref=}"
      [[ -n "$FRONT_REF" ]] || { echo "--front-ref exige um valor (branch, tag ou commit)." >&2; exit 2; }
      shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
if [[ ! "$JOBS" =~ ^[1-6]$ ]]; then
  echo "--jobs inválido: '$JOBS' (use 1..6)." >&2
  exit 2
fi

# Ref da API: falha cedo (ref inexistente ou stack de pé em outra ref), antes de subir
# qualquer worker ou rodar flows. Em --jobs 1 confere a stack do ambiente atual; em
# paralelo confere o w1 aqui e o workers-up.sh confere/sobe os demais.
REF_ARGS=()
[[ -n "$API_REF" ]] && REF_ARGS+=(--ref "$API_REF")
[[ -n "$FRONT_REF" ]] && REF_ARGS+=(--front-ref "$FRONT_REF")
if (( ${#REF_ARGS[@]} > 0 && DRY_RUN == 0 )); then
  if [[ "$JOBS" -eq 1 ]]; then
    bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" --verify-ref || {
      echo "[suite] ERRO: ${REF_ARGS[*]} recusado (veja acima); nenhum flow rodou." >&2
      exit 2
    }
  else
    bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" --verify-ref 1 || {
      echo "[suite] ERRO: ${REF_ARGS[*]} recusado (veja acima); nenhum worker subiu e nenhum flow rodou." >&2
      exit 2
    }
  fi
fi

# Não usar GROUPS: é variável especial do bash (grupos do usuário) e ignora atribuição.
if (( ${#RERUN_FILES[@]} > 0 )); then
  if (( ${#ARGS[@]} > 0 )); then
    echo "--rerun-failed não combina com grupos explícitos (${ARGS[*]})." >&2
    exit 2
  fi
  # Coluna 3 = falhas NOVA do grupo; arquivo antigo (só grupo+rc) usa o rc.
  mapfile -t SELECTED < <(awk -F'\t' '$1 != "" { nf = ($3 == "" ? $2 : $3); if (nf + 0 > 0 && !seen[$1]++) print $1 }' "${RERUN_FILES[@]}")
  if (( ${#SELECTED[@]} == 0 )); then
    echo "=== --rerun-failed: nenhum grupo com falha NOVA em ${RERUN_FILES[*]} — nada a rodar. ==="
    exit 0
  fi
  echo "=== --rerun-failed: grupos com falha NOVA: ${SELECTED[*]} ==="
elif [[ ${#ARGS[@]} -eq 0 ]]; then
  SELECTED=(base A B C D E F cnpj cat f2 ocom ocomoff G)
else
  SELECTED=("${ARGS[@]}")
fi

# Grupos fatiados (`A`/`D`) e a absorção de `legib` por `base` (WORKS-64). No modo
# paralelo as metades viram grupos independentes agendados pelo LPT; em --jobs 1 os
# aliases A/D rodam o lote inteiro em um batch (menos um seed/cenário).
if [[ "$JOBS" -eq 1 ]]; then
  have_legib=0 have_base=0
  for g in "${SELECTED[@]}"; do
    case "$g" in
      base) have_base=1 ;;
      legib|LEGIB) have_legib=1 ;;
    esac
  done
  if (( have_base == 1 && have_legib == 1 )); then
    echo "[suite] legib já roda dentro de base (mesmo seed); ignorando o grupo legib." >&2
    mapfile -t SELECTED < <(printf '%s\n' "${SELECTED[@]}" | grep -vx 'legib\|LEGIB')
  fi
  EXPANDED=("${SELECTED[@]}")
else
  expand_groups "${SELECTED[@]}"
  # Valida já expandido (antes de subir worker nenhum).
  for g in "${EXPANDED[@]}"; do
    if [[ -z "$(group_tsv_names "$g")" && "$g" != "G" && "$g" != "g" ]]; then
      echo "Grupo desconhecido: $g (use --list)" >&2
      exit 2
    fi
  done
fi

# --dry-run: imprime o plano do escalonador e sai, sem tocar na stack.
if (( DRY_RUN == 1 )); then
  if [[ "$JOBS" -eq 1 ]]; then
    echo "=== PLANO (--jobs 1, sequencial): grupos=(${EXPANDED[*]}) ==="
    total=0
    for g in "${EXPANDED[@]}"; do total=$(( total + $(group_weight "$g") )); done
    echo "    ordem: ${EXPANDED[*]}"
    echo "    carga estimada total: ${total}s"
    flows_n=0
    for g in "${EXPANDED[@]}"; do
      for _f in $(group_flows "$g"); do flows_n=$(( flows_n + 1 )); done
    done
    echo "    flows: $flows_n"
    exit 0
  fi
  lpt_schedule "$JOBS" "${EXPANDED[@]}"
  echo "=== PLANO LPT (--jobs $JOBS): grupos=(${EXPANDED[*]}) ==="
  print_lpt_plan
  flows_n=0
  for g in "${EXPANDED[@]}"; do
    for _f in $(group_flows "$g"); do flows_n=$(( flows_n + 1 )); done
  done
  echo "    flows: $flows_n"
  exit 0
fi

TOTAL_FAILS=0

STAMP=$(date +%Y%m%d-%H%M%S)
SUITE_RUNS_DIR="$(bash -c 'source "$1" >/dev/null; printf "%s" "$RUNS_DIR"' _ "$E2E_ROOT/scripts/lib.sh")"
KNOWN_TOTAL=0
RED_GROUPS=()

run_fault() {
  local name="$1" mode="$2" scen="$3" flow="$4" prepare="${5:-reset}"
  echo "### FAULT $name — proxy=$mode — cenário=$scen — banco=$prepare"
  bash "$E2E_ROOT/scripts/proxy-mode.sh" pass >/dev/null
  if [[ "$prepare" == "skip_reset" ]]; then
    # Fault que não toca no banco (ex.: 502 no boot): preserva a massa atual.
    echo "### FAULT $name — db-seed --reset pulado"
  else
    bash "$E2E_ROOT/scripts/db-seed.sh" --reset || return 90
  fi
  if [[ "$scen" != "none" ]]; then
    bash "$E2E_ROOT/db/scenarios/$scen" || return 91
  fi
  bash "$E2E_ROOT/scripts/proxy-mode.sh" "$mode"
  bash "$E2E_ROOT/scripts/run-flow.sh" "$E2E_ROOT/flows/$flow"
  local rc=$?
  bash "$E2E_ROOT/scripts/proxy-mode.sh" pass >/dev/null
  return $rc
}

run_group() {
  local g="$1"
  case "$g" in
    # `base` absorveu os flows de legib (mesmo seed `none`): mesma massa, um seed só.
    base) bash "$E2E_ROOT/scripts/run-flows.sh" base none "${BASE_FLOWS[@]}" "${LEGIB_FLOWS[@]}" ;;
    A|a)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_a onda2_lote_a.sh "${LOTE_A_FLOWS[@]}" ;;
    A1|a1) bash "$E2E_ROOT/scripts/run-flows.sh" lote_a1 onda2_lote_a.sh "${LOTE_A1_FLOWS[@]}" ;;
    A2|a2) bash "$E2E_ROOT/scripts/run-flows.sh" lote_a2 onda2_lote_a.sh "${LOTE_A2_FLOWS[@]}" ;;
    B|b)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_b onda2_lote_b.sh "${LOTE_B_FLOWS[@]}" ;;
    C|c)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_c onda2_lote_c.sh "${LOTE_C_FLOWS[@]}" ;;
    D|d)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_d onda2_lote_d.sh "${LOTE_D_FLOWS[@]}" ;;
    D1|d1) bash "$E2E_ROOT/scripts/run-flows.sh" lote_d1 onda2_lote_d.sh "${LOTE_D1_FLOWS[@]}" ;;
    D2|d2) bash "$E2E_ROOT/scripts/run-flows.sh" lote_d2 onda2_lote_d.sh "${LOTE_D2_FLOWS[@]}" ;;
    E|e)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_e onda2_lote_e.sh "${LOTE_E_FLOWS[@]}" ;;
    F|f)  bash "$E2E_ROOT/scripts/run-flows.sh" lote_f onda2_lote_f.sh "${LOTE_F_FLOWS[@]}" ;;
    cnpj|CNPJ) bash "$E2E_ROOT/scripts/run-flows.sh" cnpj w2f2_cnpj.sh "${CNPJ_FLOWS[@]}" ;;
    cat|CAT) bash "$E2E_ROOT/scripts/run-flows.sh" cat f28_catalogo_duplicatas.sh "${CAT_FLOWS[@]}" ;;
    f2|F2) bash "$E2E_ROOT/scripts/run-flows.sh" f2 f2_fotos_os.sh "${F2_FLOWS[@]}" ;;
    ocom|OCOM)
      # WhatsApp automático (Fake WAHA WORKING + API com WAHA) só durante o grupo;
      # waha-group.sh down desfaz o que o up mexeu e os demais grupos seguem com noop.
      # Interrupção no meio (Ctrl-C, SIGTERM do orquestrador): o trap EXIT chama
      # waha_group_cleanup enquanto WAHA_GROUP_ACTIVE=1.
      # WORKS-69: se o `ocom` é o ÚLTIMO grupo desta fila E o worker é efêmero (k>=2 que
      # esta execução subiu e derruba no fim), o down pula o reboot que devolve a API ao
      # noop — 1 boot economizado, a API cai com o worker. Em qualquer outro caso (w1,
      # --keep-workers, componente já no ar, ou algum grupo depois do ocom) o reboot
      # completo é obrigatório: há quem rode depois e precise da API em noop.
      local o_rc=0 ocom_skip=0
      if ocom_skip_teardown_reboot "$g"; then
        ocom_skip=1
        echo "[suite] ocom é o último grupo do w${E2E_SUITE_WORKER:-?} (worker efêmero): o teardown NÃO religa a API sem WAHA (E2E_WAHA_SKIP_TEARDOWN_REBOOT=1; 1 boot economizado)."
      fi
      WAHA_SKIP_REBOOT=$ocom_skip
      WAHA_GROUP_ACTIVE=1
      if ! bash "$E2E_ROOT/scripts/waha-group.sh" up; then
        E2E_WAHA_SKIP_TEARDOWN_REBOOT="$ocom_skip" bash "$E2E_ROOT/scripts/waha-group.sh" down || true
        WAHA_GROUP_ACTIVE=0
        printf 'WAHA_SETUP_FAIL\tVERMELHO\t-\n' >"$SUITE_RUNS_DIR/grupos-ocom.tsv"
        return 92
      fi
      bash "$E2E_ROOT/scripts/run-flows.sh" ocom works17_operacao_comercial.sh "${OCOM_FLOWS[@]}" || o_rc=$?
      if ! E2E_WAHA_SKIP_TEARDOWN_REBOOT="$ocom_skip" bash "$E2E_ROOT/scripts/waha-group.sh" down; then
        # API possivelmente ainda com WAHA (ou fora do ar): os grupos seguintes dariam
        # NOVA falso. Marca o ocom vermelho e o run_sequential para por aqui.
        echo "[suite] ERRO: waha-group.sh down falhou; confira a API :${E2E_API_PORT:-?} e o Fake WAHA (rode down de novo). Grupos restantes deste worker pulados." >&2
        printf 'WAHA_TEARDOWN_FAIL\tVERMELHO\t-\n' >>"$SUITE_RUNS_DIR/grupos-ocom.tsv"
        WAHA_TEARDOWN_FAILED=1
        o_rc=$((o_rc + 1))
      fi
      WAHA_GROUP_ACTIVE=0
      return "$o_rc"
      ;;
    ocomoff|OCOMOFF)
      # Mesmo cenário do ocom, mas com o provider noop (WhatsApp desconectado): bloqueios.
      bash "$E2E_ROOT/scripts/run-flows.sh" ocomoff works17_operacao_comercial.sh "${OCOMOFF_FLOWS[@]}" ;;
    legib|LEGIB) bash "$E2E_ROOT/scripts/run-flows.sh" legib none "${LEGIB_FLOWS[@]}" ;;
    smoke)
      local s_fails=0 batch scen flow
      for batch in "${SMOKE_BATCHES[@]}"; do
        scen="${batch%%:*}"; flow="${batch#*:}"
        bash "$E2E_ROOT/scripts/run-flows.sh" "smoke_${flow%.yaml}" "$scen" "$flow" \
          || s_fails=$((s_fails + 1))
      done
      return "$s_fails"
      ;;
    G|g)
      local g_fails=0
      run_fault "boot_502" "502" "none" "faults/sad_proxy_502_boot.yaml" "skip_reset" || g_fails=$((g_fails + 1))
      run_fault "R53_atomic_502" "502:POST:/v1/service-orders" "onda2_lote_a.sh" "faults/f24_new_order_atomic_502.yaml" || g_fails=$((g_fails + 1))
      run_fault "R54_merge_502" "502:POST:/merge" "onda2_lote_e.sh" "faults/f24_merge_502.yaml" || g_fails=$((g_fails + 1))
      return "$g_fails"
      ;;
    *)
      echo "Grupo desconhecido: $g (use --list)" >&2
      return 2
      ;;
  esac
}

run_sequential() {
  local g rc nf nk result_file flows_file
  # Filho do orquestrador paralelo grava onde ele pediu; execução avulsa grava a sua.
  result_file="${E2E_SUITE_RESULT_FILE:-$SUITE_RUNS_DIR/suite-result-$STAMP.tsv}"
  flows_file="$SUITE_RUNS_DIR/suite-flows-$STAMP.tsv"
  [[ -n "${E2E_SUITE_RESULT_FILE:-}" ]] || : >"$result_file"
  : >"$flows_file"
  for g in "${SELECTED[@]}"; do
    run_group "$g"
    rc=$?
    read -r nf nk < <(classify_group "$g" "$rc" "$SUITE_RUNS_DIR" "$flows_file")
    TOTAL_FAILS=$((TOTAL_FAILS + nf))
    KNOWN_TOTAL=$((KNOWN_TOTAL + nk))
    (( nf > 0 )) && RED_GROUPS+=("$g")
    # Resultado por grupo (grupo, rc, NOVA, KNOWN) para o orquestrador paralelo e o
    # --rerun-failed, sem depender do exit code (limitado a 0..255).
    printf '%s\t%s\t%s\t%s\n' "$g" "$rc" "$nf" "$nk" >>"$result_file"
    (( WAHA_TEARDOWN_FAILED == 1 )) && break
  done
  SEQ_RESULT_FILE="$result_file"
  SEQ_FLOWS_FILE="$flows_file"
}

# Desfaz o waha-group.sh up de um ocom interrompido no meio (este processo, --jobs 1).
WAHA_GROUP_ACTIVE=0
WAHA_SKIP_REBOOT=0
WAHA_TEARDOWN_FAILED=0
# shellcheck disable=SC2329 # chamada pelo trap EXIT
waha_group_cleanup() {
  (( WAHA_GROUP_ACTIVE == 1 )) || return 0
  WAHA_GROUP_ACTIVE=0
  echo "[suite] ocom interrompido; desfazendo waha-group.sh up..." >&2
  # Mesma decisão do down normal: no worker efêmero com o `ocom` por último não há para
  # quem restaurar a API (o worker está sendo derrubado).
  E2E_WAHA_SKIP_TEARDOWN_REBOOT="$WAHA_SKIP_REBOOT" bash "$E2E_ROOT/scripts/waha-group.sh" down || echo "[suite] AVISO: waha-group.sh down falhou; rode-o de novo neste ambiente." >&2
}

if [[ "$JOBS" -eq 1 ]]; then
  trap waha_group_cleanup EXIT
  trap 'echo "[suite] interrompido." >&2; exit 130' INT TERM
  run_sequential
  print_flow_classes "$SEQ_FLOWS_FILE"
  if (( ${#RED_GROUPS[@]} > 0 )) && [[ -z "${E2E_SUITE_RESULT_FILE:-}" ]]; then
    print_rerun "$SEQ_RESULT_FILE"
  fi
  warn_slow_flows "$SEQ_FLOWS_FILE"
  echo "=== RESUMO SUÍTE: grupos=(${SELECTED[*]}) falhas=$TOTAL_FAILS (NOVA) known=$KNOWN_TOTAL ==="
  suite_exit
fi

# ---------------------------------------------------------------------------
# Modo paralelo (--jobs N >= 2)
# ---------------------------------------------------------------------------

# Distribuição: W[k] = "g1 g2 ..." (índice 1..JOBS), calculada pelo LPT dinâmico
# (lpt_schedule, definido acima com os pesos em segundos). Sem divisão hardcoded:
# mudou o conjunto de grupos, o escalonador recalcula.
PAR_GROUPS=("${EXPANDED[@]}")
lpt_schedule "$JOBS" "${PAR_GROUPS[@]}"
declare -a W=()
for ((k = 1; k <= JOBS; k++)); do W[k]="${LPT_W[$k]:-}"; done

# Workers efetivos = os que receberam algum grupo (W[1] sempre existe se houver grupos).
ACTIVE=()
for ((k = 1; k <= JOBS; k++)); do
  [[ -n "${W[k]:-}" ]] && ACTIVE+=("$k")
done
NEED=${#ACTIVE[@]}

SUITE_START=$(date +%s)
MAIN_RUNS="$E2E_ROOT/.runs"
mkdir -p "$MAIN_RUNS"

echo "=== SUÍTE PARALELA: jobs=$JOBS grupos=(${SELECTED[*]}) ==="
print_lpt_plan

# Modo portless (WORKS-60): cada worker tem rota própria na sessão atual; o teardown
# remove só essas rotas (workers-down.sh / *-stop.sh nunca derrubam o proxy).
PORTLESS_INFO="$(bash -c 'source "$1" >/dev/null; if [[ "$E2E_PORTLESS" == 1 ]]; then printf "%s" "$E2E_SESSION"; fi' _ "$E2E_ROOT/scripts/lib.sh")"
if [[ -n "$PORTLESS_INFO" ]]; then
  echo "=== portless: sessão $PORTLESS_INFO (rotas https://w<k>-<serviço>.$PORTLESS_INFO.localhost) ==="
fi

# Com --ref/--front-ref: TODO worker k>=2 com algum componente no ar é conferido
# antes do trap (only_up: confere só o que está de pé). Componente no ar em outra ref
# ou sem ref recusa aqui, sem marcar nada para derrubar.
if (( ${#REF_ARGS[@]} > 0 && NEED >= 2 )); then
  for ((k = 2; k <= NEED; k++)); do
    bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" --verify-ref "$k" --only-up || {
      echo "[suite] ERRO: w$k tem componente no ar em outra ref (ou sem ref); nada foi subido nem derrubado e nenhum flow rodou." >&2
      exit 2
    }
  done
fi

# Componentes de cada worker k>=2 que JÁ estavam no ar: nunca são derrubados. O
# cleanup só para os componentes que estavam fora do ar e que este comando subiu
# (worker inteiro fora -> workers-down.sh; parcial -> só os componentes que faltavam).
declare -A UP_BEFORE=()
STARTED=()
if (( NEED >= 2 )); then
  for ((k = 2; k <= NEED; k++)); do
    UP_BEFORE[$k]="$(bash "$E2E_ROOT/scripts/workers-up.sh" --components "$k" 2>/dev/null)"
    [[ "${UP_BEFORE[$k]}" == "api proxy web" ]] || STARTED+=("$k")
  done
fi
WORKERS_UP_RAN=0

# Worker efêmero (WORKS-69): a API dele vai ser derrubada por este comando no EXIT.
# Verdadeiro só para k>=2 quando a API não estava no ar antes do workers-up.sh (aí o
# cleanup a para: worker inteiro fora -> workers-down.sh; parcial -> api-stop.sh) e sem
# --keep-workers. O w1 nunca é derrubado pela suíte. É a única condição em que o último
# grupo `ocom` daquele worker pode pular o reboot de restauração da API.
worker_ephemeral() { # <k>
  local k="$1"
  (( k >= 2 )) || return 1
  [[ "$KEEP_WORKERS" != "1" ]] || return 1
  [[ " ${UP_BEFORE[$k]:-} " != *" api "* ]]
}

# Para no worker k só os componentes que não estavam no ar antes (web -> proxy -> api).
stop_started_components() {
  local k="$1" comp
  if [[ -z "${UP_BEFORE[$k]}" ]]; then
    bash "$E2E_ROOT/scripts/workers-down.sh" --only "$k" || true
    return
  fi
  for comp in web proxy api; do
    [[ " ${UP_BEFORE[$k]} " == *" $comp "* ]] && continue
    echo "[suite] w$k: parando $comp (subido por este comando; ${UP_BEFORE[$k]} já estavam no ar e ficam)."
    ( eval "$(bash "$E2E_ROOT/scripts/workers-up.sh" --env "$k")"; bash "$E2E_ROOT/scripts/$comp-stop.sh" ) || true
  done
}

PIDS=()
declare -A RUNS_OF=()
cleanup() {
  local pid k wskip
  for pid in "${PIDS[@]}"; do
    # Cada worker roda em sessão própria (setsid): mata o grupo inteiro (maestro/JVM).
    kill -TERM -- "-$pid" 2>/dev/null || true
  done
  # Espera os filhos (o trap deles desfaz o waha-group.sh up do ocom) e, se algum não
  # conseguiu (morto sem trap), desfaz aqui; a API/Fake WAHA rodam em setsid e
  # sobreviveriam ao kill acima. waha-group.sh serializa up/down com flock.
  for pid in "${PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  for k in "${!RUNS_OF[@]}"; do
    [[ -s "${RUNS_OF[$k]}/waha-group.state" ]] || continue
    echo "[suite] w$k: desfazendo waha-group.sh up pendente..." >&2
    # Num worker efêmero a API cai logo abaixo: pular o reboot de restauração (o que o
    # próprio worker faria) evita um boot inútil também neste caminho de exceção.
    wskip=0
    worker_ephemeral "$k" && wskip=1
    ( eval "$(bash "$E2E_ROOT/scripts/workers-up.sh" --env "$k")";
      E2E_WAHA_SKIP_TEARDOWN_REBOOT="$wskip" bash "$E2E_ROOT/scripts/waha-group.sh" down ) || true
  done
  # Nada foi subido se o workers-up.sh nem chegou a rodar.
  (( WORKERS_UP_RAN == 1 )) || return 0
  if (( ${#STARTED[@]} > 0 )); then
    if [[ "$KEEP_WORKERS" == "1" ]]; then
      echo "[suite] workers mantidos no ar (E2E_KEEP_WORKERS=1): ${STARTED[*]}. Derrube com workers-down.sh."
    else
      for k in "${STARTED[@]}"; do
        stop_started_components "$k"
      done
    fi
  fi
}
on_signal() {
  echo "[suite] interrompido; encerrando workers..." >&2
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM

if (( NEED >= 2 )); then
  WORKERS_UP_RAN=1
  bash "$E2E_ROOT/scripts/workers-up.sh" "${REF_ARGS[@]}" "$NEED" || {
    echo "[suite] ERRO: workers-up.sh $NEED falhou." >&2
    exit 1
  }
fi

# Dispara cada worker com o ambiente completo dele (tabela em workers-up.sh --env).
declare -A RESULT_FILE=() LOG_FILE=()
for k in "${ACTIVE[@]}"; do
  env_lines="$(bash "$E2E_ROOT/scripts/workers-up.sh" --env "$k")"
  RUNS_OF[$k]="$(sed -n 's/^export E2E_RUNS_DIR=//p' <<<"$env_lines")"
  mkdir -p "${RUNS_OF[$k]}"
  RESULT_FILE[$k]="${RUNS_OF[$k]}/suite-result-$STAMP.tsv"
  LOG_FILE[$k]="$MAIN_RUNS/suite-w$k.log"
  : >"${RESULT_FILE[$k]}"
  # shellcheck disable=SC2086 # W[k] é uma lista de grupos separada por espaço
  (
    # Estado/portas da stack do chamador não vazam para o worker: o env_lines do
    # workers-up.sh é a fonte única (no modo portless, portas efêmeras + E2E_WORKER).
    unset E2E_RUNS_DIR E2E_DB_NAME E2E_API_PORT E2E_PROXY_PORT E2E_WEB_PORT \
      E2E_WAHA_PORT E2E_STORAGE_NAMESPACE E2E_WORKER E2E_WEB_URL E2E_PROXY_URL E2E_API_URL
    eval "$env_lines"
    export E2E_SUITE_RESULT_FILE="${RESULT_FILE[$k]}"
    # Identidade do worker para o filho: o grupo `ocom` só pula o reboot de restauração
    # da API se for o ÚLTIMO da fila E o worker for efêmero (WORKS-69; ver run_group).
    export E2E_SUITE_WORKER="$k"
    if worker_ephemeral "$k"; then
      export E2E_SUITE_WORKER_EPHEMERAL=1
    else
      export E2E_SUITE_WORKER_EPHEMERAL=0
    fi
    # A ref já foi conferida/aplicada pelo orquestrador; o filho (--jobs 1) não reconfere.
    unset E2E_API_REF E2E_FRONT_REF
    exec setsid bash "$E2E_ROOT/scripts/run-suite.sh" --jobs 1 ${W[k]}
  ) >"${LOG_FILE[$k]}" 2>&1 &
  PIDS+=("$!")
  declare "WPID_$k=$!"
  echo "[suite] w$k iniciado (pid=$!, log=${LOG_FILE[$k]#"$E2E_ROOT"/})."
done

declare -A WRC=() WFAILS=() WWALL=()
for k in "${ACTIVE[@]}"; do
  pid_var="WPID_$k"
  wait "${!pid_var}"
  WRC[$k]=$?
  WWALL[$k]=$(( $(date +%s) - SUITE_START ))
  echo "[suite] w$k terminou (exit=${WRC[$k]}, ${WWALL[$k]}s)."
done
PIDS=()

# Soma as falhas NOVA por grupo gravadas por cada worker; grupo não reportado
# (crash) conta 1 falha NOVA e entra no re-run. O consolidado -all (grupo, rc, NOVA,
# KNOWN) inclui G e alimenta o --rerun-failed.
ALL_RESULT="$MAIN_RUNS/suite-result-$STAMP-all.tsv"
: >"$ALL_RESULT"
FAILED_GROUPS=()
declare -A WKNOWN=()
for k in "${ACTIVE[@]}"; do
  wf=0
  wk=0
  declare -A SEEN=()
  while IFS=$'\t' read -r g rc nf nk; do
    [[ -n "$g" ]] || continue
    SEEN[$g]=1
    nf="${nf:-$rc}"; nk="${nk:-0}"
    printf '%s\t%s\t%s\t%s\n' "$g" "$rc" "$nf" "$nk" >>"$ALL_RESULT"
    wk=$((wk + nk))
    if (( nf > 0 )); then
      wf=$((wf + nf))
      FAILED_GROUPS+=("w$k:$g(nova=$nf)")
      RED_GROUPS+=("$g")
    fi
  done <"${RESULT_FILE[$k]}"
  for g in ${W[k]}; do
    if [[ -z "${SEEN[$g]:-}" ]]; then
      echo "[suite] AVISO w$k: grupo $g não reportado (exit=${WRC[$k]}); contando 1 falha NOVA. Veja ${LOG_FILE[$k]}." >&2
      printf '%s\t%s\t%s\t%s\n' "$g" 1 1 0 >>"$ALL_RESULT"
      wf=$((wf + 1))
      FAILED_GROUPS+=("w$k:$g(incompleto)")
      RED_GROUPS+=("$g")
    fi
  done
  unset SEEN
  WFAILS[$k]=$wf
  WKNOWN[$k]=$wk
  TOTAL_FAILS=$((TOTAL_FAILS + wf))
  KNOWN_TOTAL=$((KNOWN_TOTAL + wk))
done

# G (faults do proxy) é agendado pelo LPT como qualquer grupo: roda no worker que
# recebeu ele, com o proxy/DB/flows-mirror daquele worker (nada em G fixa :8086 —
# os faults só mexem em $RUNS_DIR/proxy.mode, que é por worker). Dentro do worker
# ele é o último grupo da lista, para as trocas de modo do proxy ficarem isoladas.

# Consolidação: lê os grupos-*.tsv de cada worker (só os gravados nesta execução) num
# TSV único worker/grupo/flow/status/duração/classe (OK, NOVA ou KNOWN).
CONSOLIDATED="$MAIN_RUNS/suite-jobs-$STAMP.tsv"
FLOW_CLASSES="$MAIN_RUNS/suite-flows-$STAMP-all.tsv"
: >"$CONSOLIDATED"
: >"$FLOW_CLASSES"
for k in "${ACTIVE[@]}"; do
  for g in ${W[k]}; do
    while read -r tsv_name; do
      tsv="${RUNS_OF[$k]}/grupos-$tsv_name.tsv"
      [[ -f "$tsv" ]] || continue
      (( $(stat -c %Y "$tsv") >= SUITE_START )) || continue
      while IFS=$'\t' read -r flow status dur; do
        [[ -n "$flow" ]] || continue
        cls="OK"
        if [[ "$status" != "VERDE" ]]; then
          if is_known "$flow"; then cls="KNOWN"; else cls="NOVA"; fi
        elif is_known "$flow"; then
          cls="OK_KNOWN"
        fi
        printf 'w%s\t%s\t%s\t%s\t%s\t%s\n' "$k" "$g" "$flow" "$status" "$dur" "$cls" >>"$CONSOLIDATED"
        printf 'w%s/%s\t%s\t%s\t%s\t%s\n' "$k" "$g" "$flow" "$status" "$cls" "$dur" >>"$FLOW_CLASSES"
      done <"$tsv"
    done < <(group_tsv_names "$g")
  done
done

WALL=$(( $(date +%s) - SUITE_START ))
echo
echo "=== RESUMO SUÍTE PARALELA (jobs=$JOBS) ==="
for k in "${ACTIVE[@]}"; do
  printf '  w%s: grupos=(%s) nova=%s known=%s exit=%s wall=%ss log=%s\n' \
    "$k" "${W[k]}" "${WFAILS[$k]}" "${WKNOWN[$k]}" "${WRC[$k]}" "${WWALL[$k]}" "${LOG_FILE[$k]#"$E2E_ROOT"/}"
done
echo "  flows consolidados: $(wc -l <"$CONSOLIDATED") em ${CONSOLIDATED#"$E2E_ROOT"/}"
print_flow_classes "$FLOW_CLASSES"
warn_slow_flows "$FLOW_CLASSES"
if (( ${#FAILED_GROUPS[@]} > 0 )); then
  echo "  grupos com falha NOVA: ${FAILED_GROUPS[*]}"
fi
if (( ${#RED_GROUPS[@]} > 0 )); then
  print_rerun "$ALL_RESULT"
fi
echo "=== RESUMO SUÍTE: grupos=(${SELECTED[*]}) jobs=$JOBS falhas=$TOTAL_FAILS (NOVA) known=$KNOWN_TOTAL wall=${WALL}s ==="
suite_exit
