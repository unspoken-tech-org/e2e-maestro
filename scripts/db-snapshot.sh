#!/usr/bin/env bash
# Cache local de snapshots SQL dos cenários pesados de `db/scenarios/*.sh`.
#
# Motivo: cada cenário (ex.: `onda2_lote_f.sh`, `onda2_lote_e.sh`) monta a massa
# com dezenas de chamadas HTTP + `psql` (2–4 min por execução de grupo). O estado
# final do banco para o mesmo conjunto (migrations + script do cenário + SQLs base
# + dia) é sempre o mesmo, então dá para tirar um `pg_dump` uma vez e restaurá-lo
# nas execuções seguintes em 1 invocação `psql`.
#
# Chave de cache (`<cenario>-<hash>.sql`): inclui
#   - hash das migrations Flyway da API em uso nesta stack (`$RUNS_DIR/api.source`
#     ou `$API_DIR`) + versão do Flyway aplicada no banco;
#   - hash do próprio script do cenário;
#   - hash dos SQLs base (`db/sql/[0-9][0-9]_*.sql`) e de `db/metadata.env`;
#   - formato do snapshot e a data do dia (`date +%F`): a massa usa datas relativas
#     (`now() - interval '10 days'`) e o `.env` do cenário carrega rótulos de data
#     (ex.: `R50_RANGE_END_LABEL`, `RITA_LAST_VISIT`), então um snapshot de ontem
#     não serve para hoje.
#
# Opt-out: `E2E_DB_SNAPSHOT=0` desliga leitura e escrita do cache (cenário roda
# inteiro, sempre). O cache nunca derruba a execução: qualquer falha de
# `pg_dump`/restauração cai de volta para o caminho completo.
#
# Guardas (WORKS-83): o `docker exec` no container E2E só acontece se ele publicar
# exatamente `E2E_DB_PORT` (senão o dump poderia vir de outro banco); e antes de
# publicar, o dump precisa conter os IDs que o `.env` do cenário registra
# (ver `db_snapshot_dump_has_markers`), senão o par `.sql` + `.env` é descartado.
#
# Uso como biblioteca (nos cenários):
#   source "$S/db-snapshot.sh"
#   if db_snapshot_try_restore <nome> "${BASH_SOURCE[0]}" "$out"; then cat "$out"; exit 0; fi
#   ...monta a massa...
#   db_snapshot_save <nome> "${BASH_SOURCE[0]}" "$out"
#
# Uso direto (diagnóstico, sem tocar no banco):
#   bash workshop-e2e-stack/scripts/db-snapshot.sh key db/scenarios/onda2_lote_f.sh
#   bash workshop-e2e-stack/scripts/db-snapshot.sh paths lote_f db/scenarios/onda2_lote_f.sh
#   bash workshop-e2e-stack/scripts/db-snapshot.sh status
set -euo pipefail

# Nos cenários o lib.sh já foi carregado; no uso direto (CLI) carregamos aqui.
if [[ -z "${E2E_ROOT:-}" || -z "${RUNS_DIR:-}" ]]; then
  # shellcheck source=scripts/lib.sh
  source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"
fi

DB_SNAPSHOT_FORMAT="3"
DB_SNAPSHOT_DIR="${E2E_DB_SNAPSHOTS_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/workshop-e2e-stack/db-snapshots}"

# Mesmo TRUNCATE do db-reset.sh (preserva o histórico do Flyway). Vai na MESMA
# transação do dump na restauração: se o dump falhar, o banco volta ao estado
# semeado e o cenário roda inteiro.
DB_SNAPSHOT_TRUNCATE_SQL="$(cat <<'SQL'
DO $$
DECLARE
  tbls text;
BEGIN
  SELECT string_agg(format('%I.%I', schemaname, tablename), ', ')
  INTO tbls
  FROM pg_tables
  WHERE schemaname = 'public'
    AND tablename <> 'flyway_schema_history';

  IF tbls IS NOT NULL THEN
    EXECUTE 'TRUNCATE TABLE ' || tbls || ' RESTART IDENTITY CASCADE';
  END IF;
END $$;
SQL
)"

db_snapshot_enabled() {
  [[ "${E2E_DB_SNAPSHOT:-1}" != "0" ]]
}

# Diretório da API que esta stack roda de fato (worktree do --ref, se houver).
# Imprime o caminho; retorna 1 quando não há (ex.: fora do stack).
db_snapshot_api_source() {
  local f="$RUNS_DIR/api.source" src=""
  if [[ -f "$f" ]]; then
    src="$(sed -n '3p' "$f")"
    if [[ -n "$src" && -d "$src" ]]; then
      printf '%s\n' "$src"
      return 0
    fi
  fi
  src="${API_DIR:-}"
  if [[ -n "$src" && -d "$src" ]]; then
    printf '%s\n' "$src"
    return 0
  fi
  return 1
}

# Hash estável de um arquivo: só nome + conteúdo (o caminho absoluto varia por
# worktree e não deve mudar a chave).
db_snapshot_file_hash() {
  local f="$1"
  printf '%s %s\n' "$(basename "$f")" "$(sha256sum <"$f" | cut -d' ' -f1)"
}

# Hash estável de um diretório de SQL (caminhos relativos + conteúdo, ordem fixa).
db_snapshot_dir_hash() {
  local dir="$1" f
  [[ -d "$dir" ]] || return 0
  ( cd "$dir" && find . -type f -name '*.sql' | sort | while IFS= read -r f; do
    printf '%s %s\n' "$f" "$(sha256sum <"$f" | cut -d' ' -f1)"
  done )
}

# Chave do snapshot para <script> (hash curto, estável enquanto nada muda).
db_snapshot_key() {
  local script="$1" api_src mig_dir meta="$E2E_ROOT/db/metadata.env" f
  api_src="$(db_snapshot_api_source || true)"
  mig_dir=""
  if [[ -n "$api_src" ]]; then
    mig_dir="$api_src/apps/api/src/main/resources/db/migration/postgresql"
  fi
  {
    printf 'format=%s\n' "$DB_SNAPSHOT_FORMAT"
    printf 'date=%s\n' "$(date +%F)"
    printf 'flyway=%s\n' "$(flyway_version || true)"
    db_snapshot_dir_hash "$mig_dir"
    db_snapshot_file_hash "$script"
    for f in "$E2E_ROOT"/db/sql/[0-9][0-9]_*.sql; do
      [[ -f "$f" ]] || continue
      db_snapshot_file_hash "$f"
    done
    [[ -f "$meta" ]] && db_snapshot_file_hash "$meta"
  } | sha256sum | cut -c1-16
}

# Preenche DB_SNAPSHOT_KEY/DB_SNAPSHOT_SQL/DB_SNAPSHOT_ENV para <nome> <script>.
db_snapshot_paths() {
  local name="$1" script="$2"
  DB_SNAPSHOT_KEY="$(db_snapshot_key "$script")"
  DB_SNAPSHOT_SQL="$DB_SNAPSHOT_DIR/${name}-${DB_SNAPSHOT_KEY}.sql"
  DB_SNAPSHOT_ENV="$DB_SNAPSHOT_DIR/${name}-${DB_SNAPSHOT_KEY}.env"
}

# Container do Postgres E2E (container_name fixo em db/compose.e2e.yml). Usado para
# rodar o pg_dump de dentro dele: o pg_dump do host, se de major maior que o server,
# emite GUCs que o servidor não conhece (ex.: `transaction_timeout` no PG17+) e o
# restore quebra. Imprime o nome do container; retorna 1 quando não dá para usar
# (host remoto, sem docker, container parado ou container que não publica
# `E2E_DB_PORT`: aí o `docker exec` gravaria outro banco no cache — WORKS-83).
db_snapshot_db_container() {
  local c="${E2E_DB_CONTAINER:-workshop-e2e-stack-db}"
  case "${E2E_DB_HOST:-127.0.0.1}" in
    127.0.0.1|localhost|::1) ;;
    *) return 1 ;;
  esac
  command -v docker >/dev/null 2>&1 || return 1
  grep -qx "$c" < <(docker ps --format '{{.Names}}' 2>/dev/null) || return 1
  # `docker port` lista cada bind como <ip>:<porta> (ou [ipv6]:<porta>); basta um
  # deles terminar na porta configurada. Sem porta publicada, a saída é vazia.
  docker port "$c" 5432/tcp 2>/dev/null |
    awk -F: -v p="$E2E_DB_PORT" '$NF == p { ok = 1 } END { exit(ok ? 0 : 1) }' || return 1
  printf '%s\n' "$c"
}

# pg_dump só dos dados (schema já existe: é o mesmo que o Flyway criou).
db_snapshot_pg_dump() {
  local out_file="$1" err="$2" container=""
  local args=(
    --data-only
    --no-owner
    --no-privileges
    --exclude-table=public.flyway_schema_history
  )
  # --disable-triggers evita depender da ordem das FKs no COPY (exige superusuário,
  # que é o POSTGRES_USER do container E2E). Se falhar, tenta de novo sem a flag, e
  # sem filtro de saneamento (dump feito pelo binário do próprio container).
  if container="$(db_snapshot_db_container)"; then
    if docker exec "$container" pg_dump -U "$E2E_DB_USER" -d "$E2E_DB_NAME" \
      "${args[@]}" --disable-triggers >"$out_file" 2>"$err"; then
      return 0
    fi
    if docker exec "$container" pg_dump -U "$E2E_DB_USER" -d "$E2E_DB_NAME" \
      "${args[@]}" >"$out_file" 2>"$err"; then
      return 0
    fi
  fi
  # Fallback: pg_dump do host. O saneamento remove GUCs que o servidor pode não
  # conhecer (pg_dump mais novo que o server) para o dump ser restaurável.
  local host_args=(
    -h "$E2E_DB_HOST"
    -p "$E2E_DB_PORT"
    -U "$E2E_DB_USER"
    -d "$E2E_DB_NAME"
    "${args[@]}"
  )
  if PGPASSWORD="$E2E_DB_PASSWORD" pg_dump "${host_args[@]}" --disable-triggers 2>"$err" \
    | sed '/^SET transaction_timeout/d' >"$out_file"; then
    return 0
  fi
  PGPASSWORD="$E2E_DB_PASSWORD" pg_dump "${host_args[@]}" 2>"$err" \
    | sed '/^SET transaction_timeout/d' >"$out_file"
}

# Tabela onde vive o ID guardado numa variável do `.env` do cenário (padrões dos
# `db/scenarios/onda2_lote_[ef].sh`: `*_CUSTOMER`, `*_DEVICE[_X]`, `*_ORDER[_X]` e
# os 6 IDs de OS do R50). Imprime a tabela; retorna 1 para variável que não é ID
# (códigos `*_ORDER_CODE`, totais, rótulos de data...).
db_snapshot_id_table() {
  case "$1" in
    *_CUSTOMER) printf 'customers\n' ;;
    *_DEVICE|*_DEVICE_[A-Z]) printf 'customer_devices\n' ;;
    *_ORDER|*_ORDER_[A-Z0-9]|R50_NOVO|R50_URGENT|R50_REVISION|R50_READY_URGENT|R50_DELIVERED|R50_DISPOSED)
      printf 'service_orders\n' ;;
    *) return 1 ;;
  esac
}

# Marcadores de <env-file> no formato `<tabela>\t<id>\t<probe>` (probe = valor da
# coluna `name` do cliente no banco CONFIGURADO, para o dump ter que bater id e
# conteúdo; vazia nas outras tabelas). Imprime os marcadores; retorna 1 se o
# `.env` não registra nenhum ID (não há como validar o dump).
db_snapshot_markers() {
  local env_file="$1" line var id table="" markers="" customer_ids="" names=""
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z][A-Z0-9_]*)=([1-9][0-9]*)$ ]] || continue
    var="${BASH_REMATCH[1]}" id="${BASH_REMATCH[2]}"
    table="$(db_snapshot_id_table "$var")" || continue
    markers+="$table	$id	"$'\n'
    [[ "$table" == customers ]] && customer_ids+="$id,"
  done <"$env_file"
  [[ -n "$markers" ]] || return 1
  if [[ -n "$customer_ids" ]]; then
    # Nome com barra invertida é escapado no COPY e curinga de glob atrapalharia a
    # montagem do marcador; nesses casos fica só o id como marcador.
    names="$(e2e_psql -tAc "select id || E'\\t' || name from customers where id in (${customer_ids%,})" 2>/dev/null |
      awk -F'\t' 'index($2, "\\") == 0 && $2 !~ /[*?\[]/ { print $1 "\t" $2 }')" || true
    if [[ -n "$names" ]]; then
      # Mapa id -> nome em vez de `${var/pat/rep}`: no bash 5.2+ `&` no nome seria
      # expandido para o texto casado (ex.: "Silva & Filhos").
      local -A names_by_id=()
      local cust_id cust_name table_part id_part probe rebuilt_markers=""
      while IFS=$'\t' read -r cust_id cust_name; do
        [[ -n "$cust_id" ]] && names_by_id["$cust_id"]="$cust_name"
      done <<<"$names"
      while IFS=$'\t' read -r table_part id_part probe; do
        [[ -n "$table_part" ]] || continue
        if [[ "$table_part" == customers && -n "${names_by_id[$id_part]+x}" ]]; then
          probe="${names_by_id[$id_part]}"
        fi
        rebuilt_markers+="$table_part"$'\t'"$id_part"$'\t'"$probe"$'\n'
      done <<<"$markers"
      markers="$rebuilt_markers"
    fi
  fi
  printf '%s' "$markers"
}

# Retorna 0 se o dump (saída de `pg_dump --data-only`) contém, em cada tabela
# marcada, uma linha com o id (e o probe, quando houver) do `.env` do cenário.
db_snapshot_dump_has_markers() {
  local dump="$1" markers="$2"
  awk -v want="$markers" '
    BEGIN {
      n = split(want, L, "\n")
      for (i = 1; i <= n; i++) {
        if (L[i] == "") continue
        split(L[i], kv, "\t")
        key = kv[1] SUBSEP kv[2]
        if (key in left) continue
        probe[key] = kv[3]
        left[key] = 1
        missing++
        total++
      }
    }
    # COPY public.<tabela> (colunas...) FROM stdin;  -> acha a coluna `id` e a `name`
    /^COPY / {
      cur = $2
      sub(/^public\./, "", cur)
      idcol = namecol = 0
      hdr = $0
      sub(/^COPY [^ ]+ \(/, "", hdr)
      sub(/\).*$/, "", hdr)
      m = split(hdr, cols, /, */)
      for (i = 1; i <= m; i++) {
        if (cols[i] == "id") idcol = i
        if (cols[i] == "name") namecol = i
      }
      next
    }
    /^\\\.$/ { cur = ""; next }
    cur != "" && idcol > 0 {
      split($0, f, "\t")
      key = cur SUBSEP f[idcol]
      if (key in left && (probe[key] == "" || (namecol > 0 && f[namecol] == probe[key]))) {
        delete left[key]
        missing--
        if (missing == 0) exit 0
      }
    }
    END {
      if (total == 0) exit 3
      for (k in left) {
        split(k, kv, SUBSEP)
        print kv[1] " id=" kv[2]
      }
      exit(missing ? 1 : 0)
    }
  ' "$dump"
}

# Garante token de cenário em $RUNS_DIR/scenario-api-token (o dump restaurado
# apaga/muda as chaves; o token antigo é de outro banco e pode ter expirado).
# Mesma mecânica do scripts/api.sh, que é a fonte da verdade para as chamadas HTTP.
db_snapshot_ensure_api_token() {
  local base="http://127.0.0.1:${E2E_API_PORT:-8085}" key="" token_file="$RUNS_DIR/scenario-api-token"
  local key_file="$RUNS_DIR/scenario-api-key"
  if [[ -s "$token_file" ]]; then
    return 0
  fi
  if [[ ! -s "$key_file" ]]; then
    key="e2e-scenario-$(python3 -c 'import secrets;print(secrets.token_hex(16))')"
    if ! bash "$E2E_ROOT/scripts/keygen.sh" --role ADMIN --name e2e-scenario-data --key "$key" >/dev/null; then
      return 1
    fi
    printf '%s' "$key" >"$key_file"
  fi
  curl -sf -X POST "$base/api/auth/token" -H "X-API-Key: $(cat "$key_file")" \
    -H 'Content-Type: application/json' -d '{"appVersion":"e2e-scenario"}' |
    python3 -c 'import json,sys;print(json.load(sys.stdin)["accessToken"])' >"$token_file"
}

# Tenta restaurar o snapshot de <nome>. Retorna 0 = restaurado (o chamador só
# imprime o .env e encerra), 1 = miss/falha (rode o cenário completo),
# 2 = restaurado mas sem token da API (não adianta rodar o cenário).
db_snapshot_try_restore() {
  local name="$1" script="$2" env_file="$3" restore_file="" lock_file="" snap_sql_copy="" snap_env_copy=""
  if ! db_snapshot_enabled; then
    echo "[snapshot] desativado (E2E_DB_SNAPSHOT=0): rodando o cenário completo." >&2
    return 1
  fi
  db_snapshot_paths "$name" "$script"
  mkdir -p "$DB_SNAPSHOT_DIR"
  lock_file="$DB_SNAPSHOT_DIR/.${name}-${DB_SNAPSHOT_KEY}.lock"
  snap_sql_copy="$(mktemp)"
  snap_env_copy="$(mktemp)"
  # Lê o par .sql + .env sob lock compartilhado (quando flock existir) para
  # impedir pareamento cruzado em cache miss concorrente entre workers (ex: E x G).
  local copied=0
  if command -v flock >/dev/null 2>&1; then
    (
      flock -s 9
      if [[ -s "$DB_SNAPSHOT_SQL" && -s "$DB_SNAPSHOT_ENV" ]]; then
        cp "$DB_SNAPSHOT_SQL" "$snap_sql_copy"
        cp "$DB_SNAPSHOT_ENV" "$snap_env_copy"
        exit 0
      fi
      exit 1
    ) 9>"$lock_file" && copied=1 || copied=0
  elif [[ -s "$DB_SNAPSHOT_SQL" && -s "$DB_SNAPSHOT_ENV" ]]; then
    cp "$DB_SNAPSHOT_SQL" "$snap_sql_copy"
    cp "$DB_SNAPSHOT_ENV" "$snap_env_copy"
    copied=1
  fi
  if [[ "$copied" -ne 1 ]]; then
    rm -f "$snap_sql_copy" "$snap_env_copy"
    echo "[snapshot] miss ($name, key $DB_SNAPSHOT_KEY): rodando o cenário completo." >&2
    return 1
  fi
  echo "[snapshot] hit ($name, key $DB_SNAPSHOT_KEY): restaurando $DB_SNAPSHOT_SQL" >&2
  restore_file="$(mktemp)"
  {
    printf '%s\n' "$DB_SNAPSHOT_TRUNCATE_SQL"
    printf "\\\\i '%s'\n" "$snap_sql_copy"
  } >"$restore_file"
  if ! e2e_psql -q --single-transaction -f "$restore_file"; then
    rm -f "$restore_file" "$snap_sql_copy" "$snap_env_copy"
    echo "[snapshot] AVISO: restauração falhou (transação revertida); rodando o cenário completo." >&2
    return 1
  fi
  rm -f "$restore_file" "$snap_sql_copy"
  mv -f "$snap_env_copy" "$env_file"
  rm -f "$RUNS_DIR/scenario-api-key" "$RUNS_DIR/scenario-api-token"
  if ! db_snapshot_ensure_api_token; then
    echo "[snapshot] ERRO: falha ao obter token da API em http://127.0.0.1:${E2E_API_PORT:-8085}." >&2
    return 2
  fi
  echo "[snapshot] restaurado ($(wc -l <"$env_file") variáveis de $name em $env_file)." >&2
  return 0
}

# Salva o snapshot de <nome> a partir do estado atual do banco + do .env do
# cenário. Nunca falha a execução: sem cache, o cenário continua funcionando.
db_snapshot_save() {
  local name="$1" script="$2" env_file="$3" tmp_sql="" tmp_env="" err="" lock_file="" markers="" missing=""
  if ! db_snapshot_enabled; then
    return 0
  fi
  if [[ ! -s "$env_file" ]]; then
    echo "[snapshot] AVISO: $env_file vazio; snapshot não salvo." >&2
    return 0
  fi
  if ! command -v pg_dump >/dev/null 2>&1 && ! db_snapshot_db_container >/dev/null; then
    echo "[snapshot] AVISO: pg_dump não encontrado (host nem container E2E); cache de snapshot desativado." >&2
    return 0
  fi
  db_snapshot_paths "$name" "$script"
  mkdir -p "$DB_SNAPSHOT_DIR"
  lock_file="$DB_SNAPSHOT_DIR/.${name}-${DB_SNAPSHOT_KEY}.lock"
  err="$(mktemp)"
  tmp_sql="$(mktemp "$DB_SNAPSHOT_DIR/.${name}-${DB_SNAPSHOT_KEY}.XXXXXX.sql")"
  if ! db_snapshot_pg_dump "$tmp_sql" "$err"; then
    echo "[snapshot] AVISO: pg_dump falhou ($(tr '\n' ' ' <"$err" | cut -c1-200)); snapshot não salvo." >&2
    rm -f "$tmp_sql" "$err"
    return 0
  fi
  rm -f "$err"
  # O dump tem que ser do banco CONFIGURADO com o cenário aplicado: confere os IDs
  # (e nomes de clientes) que o `.env` registra. Sem isso, um dump de outro banco
  # seria publicado e restaurado nas próximas execuções (WORKS-83).
  if ! markers="$(db_snapshot_markers "$env_file")"; then
    echo "[snapshot] AVISO: $env_file não registra nenhum ID de cenário (customers/customer_devices/service_orders); não dá para validar o dump, snapshot não salvo." >&2
    rm -f "$tmp_sql"
    return 0
  fi
  if ! missing="$(db_snapshot_dump_has_markers "$tmp_sql" "$markers")"; then
    echo "[snapshot] AVISO: pg_dump não contém os dados do cenário ($(tr '\n' ' ' <<<"$missing" | sed 's/ *$//')); o dump veio de outro banco ou o cenário não foi aplicado. Snapshot não salvo." >&2
    rm -f "$tmp_sql"
    return 0
  fi
  tmp_env="$(mktemp "$DB_SNAPSHOT_DIR/.${name}-${DB_SNAPSHOT_KEY}.XXXXXX.env")"
  cp "$env_file" "$tmp_env"
  # Publica o par .sql + .env atomicamente sob lock exclusivo para evitar
  # pareamento cruzado quando dois workers (ex: E e G) dão miss simultaneamente.
  if command -v flock >/dev/null 2>&1; then
    (
      flock -x 9
      mv -f "$tmp_sql" "$DB_SNAPSHOT_SQL"
      mv -f "$tmp_env" "$DB_SNAPSHOT_ENV"
    ) 9>"$lock_file"
  else
    mv -f "$tmp_sql" "$DB_SNAPSHOT_SQL"
    mv -f "$tmp_env" "$DB_SNAPSHOT_ENV"
  fi
  echo "[snapshot] salvo ($name, key $DB_SNAPSHOT_KEY): $DB_SNAPSHOT_SQL" >&2
}

# --- CLI (diagnóstico) -------------------------------------------------------
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  cmd="${1:-}"
  shift || true
  case "$cmd" in
    key)
      [[ $# -eq 1 ]] || { echo "Uso: db-snapshot.sh key <cenario.sh>" >&2; exit 2; }
      [[ -f "$1" ]] || { echo "ERRO: script não encontrado: $1" >&2; exit 1; }
      db_snapshot_key "$1"
      ;;
    paths)
      [[ $# -eq 2 ]] || { echo "Uso: db-snapshot.sh paths <nome> <cenario.sh>" >&2; exit 2; }
      [[ -f "$2" ]] || { echo "ERRO: script não encontrado: $2" >&2; exit 1; }
      db_snapshot_paths "$1" "$2"
      printf 'key=%s\nsql=%s\nenv=%s\n' "$DB_SNAPSHOT_KEY" "$DB_SNAPSHOT_SQL" "$DB_SNAPSHOT_ENV"
      ;;
    status)
      printf 'dir=%s\nenabled=%s\nformat=%s\n' "$DB_SNAPSHOT_DIR" \
        "$(db_snapshot_enabled && echo true || echo false)" "$DB_SNAPSHOT_FORMAT"
      printf 'api_source=%s\n' "$(db_snapshot_api_source || echo '<indisponível>')"
      for f in "$E2E_ROOT"/db/scenarios/onda2_lote_[ef].sh; do
        [[ -f "$f" ]] || continue
        printf '%s key=%s\n' "$(basename "$f")" "$(db_snapshot_key "$f")"
      done
      if [[ -d "$DB_SNAPSHOT_DIR" ]]; then
        find "$DB_SNAPSHOT_DIR" -maxdepth 1 -type f \( -name '*.sql' -o -name '*.env' \) -print0 |
          xargs -0 -r du -h --apparent-size
      else
        echo "(cache vazio: $DB_SNAPSHOT_DIR não existe)"
      fi
      ;;
    -h|--help|help|"")
      sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
      ;;
    *)
      echo "Comando desconhecido: $cmd (use: key | paths | status)" >&2
      exit 2
      ;;
  esac
fi
