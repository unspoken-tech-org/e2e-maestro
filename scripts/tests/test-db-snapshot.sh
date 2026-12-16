#!/usr/bin/env bash
# Testes offline do cache de snapshots (scripts/db-snapshot.sh, WORKS-83): fake
# `docker`, `pg_dump` e `psql` no PATH, nenhum banco ou container de verdade.
#
# Uso:
#   bash workshop-e2e-stack/scripts/tests/test-db-snapshot.sh
#
# Roda numa cópia temporária de scripts/ + db/ (E2E_ROOT da cópia), com cache e
# RUNS_DIR próprios: não toca na stack nem no cache do desenvolvedor.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/db-snapshot-test.XXXXXX")"
TEST_ROOT="$TMP/e2e"
BIN="$TMP/bin"
LOG="$TMP/calls.log"
SCENARIO="$TEST_ROOT/db/scenarios/onda2_lote_e.sh"

mkdir -p "$TEST_ROOT" "$BIN" "$TMP/runs" "$TMP/cache"
cp -a "$REPO_ROOT/scripts" "$TEST_ROOT/scripts"
cp "$REPO_ROOT/.env.example" "$TEST_ROOT/.env.example"
mkdir -p "$TEST_ROOT/db"
cp -a "$REPO_ROOT/db/scenarios" "$TEST_ROOT/db/scenarios"
cp -a "$REPO_ROOT/db/sql" "$TEST_ROOT/db/sql"
cp "$REPO_ROOT/db/metadata.env" "$TEST_ROOT/db/metadata.env"
rm -rf "$TEST_ROOT/scripts/__pycache__" "$TEST_ROOT/scripts/tests"

export E2E_RUNS_DIR="$TMP/runs"
export E2E_DB_SNAPSHOTS_DIR="$TMP/cache"
export E2E_DB_HOST=127.0.0.1
export E2E_DB_PORT=5545
export E2E_DB_NAME=workshop_db
export E2E_DB_USER=workshop_admin
export E2E_DB_PASSWORD=pass
unset E2E_DB_CONTAINER || true

# --- fakes -------------------------------------------------------------------
# docker ps: container padrão sempre "rodando"; docker port: o que o teste
# configurar (FAKE_DOCKER_PORT); docker exec ... pg_dump: dump de outro banco.
cat >"$BIN/docker" <<'EOF'
#!/usr/bin/env bash
echo "docker $*" >>"$FAKE_LOG"
case "$1 $2" in
  "ps --format") echo "${FAKE_DOCKER_PS:-workshop-e2e-stack-db}" ;;
  "port $E2E_DB_CONTAINER_WANTED") printf '%s\n' "$FAKE_DOCKER_PORT" ;;
esac
if [[ "$1" == exec ]]; then cat "$FAKE_EXEC_DUMP"; fi
EOF
# pg_dump do host (fallback -h/-p): dump do banco CONFIGURADO nesta porta.
cat >"$BIN/pg_dump" <<'EOF'
#!/usr/bin/env bash
echo "pg_dump $*" >>"$FAKE_LOG"
cat "$FAKE_PG_DUMP"
EOF
# psql: a consulta de nomes de clientes (probe) responde o que o teste definir.
cat >"$BIN/psql" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do [[ "$a" == *"from customers where id in"* ]] && { printf '%s\n' "$FAKE_CUSTOMER_NAMES"; exit 0; }; done
echo 20
EOF
chmod +x "$BIN"/*
export PATH="$BIN:$PATH"
export FAKE_LOG="$LOG"
E2E_DB_CONTAINER_WANTED="workshop-e2e-stack-db"
export E2E_DB_CONTAINER_WANTED

# --- fixtures: .env do cenário (formato do onda2_lote_e.sh) e dumps ------------
# `E2E_DB_CONTAINER_WANTED` não é lido por nada além do fake; se o teste definir
# E2E_DB_CONTAINER, o fake precisa acompanhar.
ENV_FILE="$TMP/scenario.env"
cat >"$ENV_FILE" <<'EOF'
RENATA_CUSTOMER=12
RENATA_OPEN_DEVICE=30
RENATA_OPEN_ORDER=44
WILLIAM_GROUP=12-30_31
XAVIER_CURRENT_ORDER_CODE=OS-0047
R46_API_409=OK
EOF
DUMP_OK="$TMP/dump-ok.sql"
cat >"$DUMP_OK" <<'EOF'
SET standard_conforming_strings = on;
COPY public.customers (id, name, insert_date, cpf, gender, email) FROM stdin;
1	Cliente Base	2026-01-01 00:00:00	00000000000	M	\N
12	Renata Lote E	2026-01-01 00:00:00	00000000001	F	\N
\.
COPY public.customer_devices (id, id_customer, id_brand_model_type, color_ids) FROM stdin;
30	12	1	{1}
\.
COPY public.service_orders (id, customer_device_id, code, problem) FROM stdin;
44	30	OS-0044	Nao liga
\.
COPY public.flyway_schema_history (installed_rank, version, success) FROM stdin;
1	1	t
\.
EOF
# Outro banco: os mesmos ids podem existir (seed igual), mas com outro conteúdo e
# sem a massa do cenário (aparelho 30 e OS 44 de outros donos; cliente 12 outro).
DUMP_OTHER="$TMP/dump-other.sql"
cat >"$DUMP_OTHER" <<'EOF'
COPY public.customers (id, name, insert_date, cpf, gender, email) FROM stdin;
12	Fulano Outro Banco	2026-01-01 00:00:00	00000000009	M	\N
\.
COPY public.customer_devices (id, id_customer, id_brand_model_type, color_ids) FROM stdin;
30	1	1	{1}
\.
COPY public.service_orders (id, customer_device_id, code, problem) FROM stdin;
44	30	OS-0044	Sem audio
\.
EOF
# Cenário sem massa: só a seed (ids do cenário não existem).
DUMP_SEED="$TMP/dump-seed.sql"
cat >"$DUMP_SEED" <<'EOF'
COPY public.customers (id, name, insert_date, cpf, gender, email) FROM stdin;
1	Cliente Base	2026-01-01 00:00:00	00000000000	M	\N
\.
EOF
export FAKE_EXEC_DUMP="$DUMP_OTHER"
export FAKE_PG_DUMP="$DUMP_OK"
FAKE_CUSTOMER_NAMES="$(printf '12\tRenata Lote E')"
export FAKE_CUSTOMER_NAMES

# --- carrega a biblioteca como os cenários carregam ---------------------------
# shellcheck source=/dev/null
source "$TEST_ROOT/scripts/lib.sh"
# shellcheck source=/dev/null
source "$TEST_ROOT/scripts/db-snapshot.sh"
[[ "$E2E_ROOT" == "$TEST_ROOT" ]] || { echo "E2E_ROOT inesperado: $E2E_ROOT" >&2; exit 1; }

CHECKS=0
cleanup() { [[ -n "${KEEP_TMP:-}" ]] || rm -rf "$TMP"; }
trap cleanup EXIT

ok() {
  CHECKS=$((CHECKS + 1))
  printf '  ok   %s\n' "$1"
}

fail() {
  printf '  FAIL %s\n' "$1" >&2
  exit 1
}

# db_snapshot_save <dump-do-host> <nomes-psql> <portas-publicadas> → rc; stderr em $TMP/stderr
save() {
  FAKE_PG_DUMP="$1" FAKE_CUSTOMER_NAMES="$2" FAKE_DOCKER_PORT="$3" \
    db_snapshot_save lote_e "$SCENARIO" "$ENV_FILE" 2>"$TMP/stderr"
}

published() { # <qtd esperada de .sql e .env publicados>
  local n
  n="$(find "$TMP/cache" -maxdepth 1 -type f \( -name '*.sql' -o -name '*.env' \) | wc -l)"
  [[ "$n" == "$((2 * $1))" ]] || fail "esperados $((2 * $1)) arquivos publicados, encontrados $n: $(ls -A "$TMP/cache")"
  # nenhum temporário ficou para trás
  [[ -z "$(find "$TMP/cache" -maxdepth 1 -name '.*' ! -name '*.lock' | grep . || true)" ]] ||
    fail "arquivo temporário sobrou no cache: $(find "$TMP/cache" -maxdepth 1 -name '.*')"
}

db_snapshot_paths lote_e "$SCENARIO"

echo "== formato do cache =="
[[ "$DB_SNAPSHOT_FORMAT" == "3" ]] || fail "DB_SNAPSHOT_FORMAT inesperado: '$DB_SNAPSHOT_FORMAT' (esperado '3')"
ok "DB_SNAPSHOT_FORMAT é 3"

echo
echo "== container em outra porta (sem E2E_DB_CONTAINER): fallback pg_dump -h/-p =="
rm -f "$TMP/cache"/*
: >"$LOG"
save "$DUMP_OK" "$(printf '12\tRenata Lote E')" "127.0.0.1:5555" || fail "save deveria retornar 0"
grep -q "^docker port workshop-e2e-stack-db 5432/tcp" "$LOG" || fail "docker port não foi consultado"
! grep -q "^docker exec " "$LOG" || fail "usou docker exec com container em outra porta"
grep -q "^pg_dump -h 127.0.0.1 -p 5545 -U workshop_admin -d workshop_db" "$LOG" || fail "fallback pg_dump -h/-p não usado: $(grep pg_dump "$LOG")"
ok "não usa docker exec; pg_dump do host em -h 127.0.0.1 -p 5545"
published 1
[[ "$(cat "$DB_SNAPSHOT_SQL")" == "$(cat "$DUMP_OK")" ]] || fail ".sql publicado não é o do banco configurado"
[[ "$(cat "$DB_SNAPSHOT_ENV")" == "$(cat "$ENV_FILE")" ]] || fail ".env publicado difere do .env do cenário"
grep -q "^\[snapshot\] salvo (lote_e" "$TMP/stderr" || fail "salvo sem mensagem: $(cat "$TMP/stderr")"
ok "publica o .sql do banco configurado + .env do cenário"

echo
echo "== container publicando a E2E_DB_PORT: usa docker exec =="
for ports in "127.0.0.1:5545" "0.0.0.0:5545" "127.0.0.1:5555
[::1]:5545"; do
  rm -f "$TMP/cache"/*
  : >"$LOG"
  FAKE_EXEC_DUMP="$DUMP_OK" save "$DUMP_SEED" "" "$ports" || fail "save deveria retornar 0 (portas: $ports)"
  grep -q "^docker exec workshop-e2e-stack-db pg_dump -U workshop_admin -d workshop_db" "$LOG" ||
    fail "docker exec não usado com portas publicadas: $ports"
  ! grep -q "^pg_dump " "$LOG" || fail "pg_dump do host usado mesmo com container válido"
  published 1
done
ok "docker exec no container quando ele publica 127.0.0.1:5545, 0.0.0.0:5545 ou [::1]:5545"

echo
echo "== container em outra porta com dados de outro banco no fallback inválido =="
# Mesmo com docker exec disponível mas em porta errada, o dump tem que ser o do
# host/porta; e se o dump (do host) não tiver o cenário, nada é publicado.
rm -f "$TMP/cache"/*
: >"$LOG"
save "$DUMP_SEED" "" "127.0.0.1:5555" || fail "save deveria retornar 0"
published 0
ok "container em outra porta + dump sem o cenário: nada publicado, rc 0"

echo
echo "== porta publicada com prefixo da E2E_DB_PORT (55450 vs 5545): não casa =="
rm -f "$TMP/cache"/*
: >"$LOG"
save "$DUMP_OK" "$(printf '12\tRenata Lote E')" "127.0.0.1:55450" || fail "save deveria retornar 0"
grep -q "^docker port workshop-e2e-stack-db 5432/tcp" "$LOG" || fail "docker port não foi consultado"
! grep -q "^docker exec " "$LOG" || fail "usou docker exec com porta publicada 55450"
grep -q "^pg_dump -h 127.0.0.1 -p 5545 -U workshop_admin -d workshop_db" "$LOG" ||
  fail "fallback pg_dump -h/-p não usado: $(grep pg_dump "$LOG")"
published 1
ok "porta 55450 não casa com 5545; usa pg_dump do host"

echo
echo "== E2E_DB_HOST remoto: não usa docker exec =="
rm -f "$TMP/cache"/*
: >"$LOG"
E2E_DB_HOST=10.0.0.5 FAKE_EXEC_DUMP="$DUMP_OK" FAKE_PG_DUMP="$DUMP_OK" \
  FAKE_CUSTOMER_NAMES="$(printf '12\tRenata Lote E')" FAKE_DOCKER_PORT="127.0.0.1:5545" \
  db_snapshot_save lote_e "$SCENARIO" "$ENV_FILE" 2>"$TMP/stderr" || fail "save deveria retornar 0"
! grep -q "^docker " "$LOG" || fail "usou docker com E2E_DB_HOST remoto: $(grep docker "$LOG")"
grep -q "^pg_dump -h 10.0.0.5 -p 5545 -U workshop_admin -d workshop_db" "$LOG" ||
  fail "pg_dump não usou o host remoto: $(grep pg_dump "$LOG")"
published 1
ok "host remoto 10.0.0.5 ignora o container e usa pg_dump -h 10.0.0.5"

echo
echo "== dump sem os dados do cenário: avisa e não publica =="
for dump in "$DUMP_OTHER" "$DUMP_SEED"; do
  rm -f "$TMP/cache"/*
  : >"$LOG"
  FAKE_EXEC_DUMP="$dump" save "$dump" "$(printf '12\tRenata Lote E')" "127.0.0.1:5545" || fail "save deveria retornar 0"
  grep -q "AVISO: pg_dump não contém os dados do cenário" "$TMP/stderr" || fail "aviso ausente: $(cat "$TMP/stderr")"
  published 0
done
if ! { grep -q "customers id=12" "$TMP/stderr" && grep -q "customer_devices id=30" "$TMP/stderr" &&
  grep -q "service_orders id=44" "$TMP/stderr"; }; then
  fail "aviso não lista os marcadores ausentes: $(cat "$TMP/stderr")"
fi
ok "outro banco (ids repetidos, conteúdo diferente) e só-seed: AVISO no stderr, sem .sql/.env, rc 0"

echo
echo "== ids iguais mas cliente com outro nome: não publica =="
rm -f "$TMP/cache"/*
FAKE_EXEC_DUMP="$DUMP_OK" save "$DUMP_OK" "$(printf '12\tOutro Nome')" "127.0.0.1:5545" || fail "save deveria retornar 0"
grep -q "customers id=12" "$TMP/stderr" || fail "probe do nome do cliente não foi aplicado: $(cat "$TMP/stderr")"
published 0
ok "id existe com outro conteúdo: AVISO e nada publicado"

echo
echo "== ID repetido no .env: deduplica marcadores =="
rm -f "$TMP/cache"/*
: >"$LOG"
ENV_DUP="$TMP/scenario-dup.env"
cat >"$ENV_DUP" <<'EOF'
RENATA_CUSTOMER=12
A_ORDER=44
B_ORDER=44
EOF
FAKE_EXEC_DUMP="$DUMP_OK" FAKE_PG_DUMP="$DUMP_OK" \
  FAKE_CUSTOMER_NAMES="$(printf '12\tRenata Lote E')" FAKE_DOCKER_PORT="127.0.0.1:5545" \
  db_snapshot_save lote_e "$SCENARIO" "$ENV_DUP" 2>"$TMP/stderr" || fail "save com ID repetido deveria retornar 0"
grep -q "^\[snapshot\] salvo (lote_e" "$TMP/stderr" || fail "ID repetido gerou falso negativo: $(cat "$TMP/stderr")"
published 1
ok "A_ORDER=44 + B_ORDER=44 deduplicado; dump válido publicado"

echo
echo "== nome de cliente com '&': probe preservado =="
rm -f "$TMP/cache"/*
ENV_AMP="$TMP/scenario-amp.env"
cat >"$ENV_AMP" <<'EOF'
RENATA_CUSTOMER=12
RENATA_OPEN_ORDER=44
EOF
DUMP_AMP="$TMP/dump-amp.sql"
cat >"$DUMP_AMP" <<'EOF'
COPY public.customers (id, name, insert_date, cpf, gender, email) FROM stdin;
12	Silva & Filhos	2026-01-01 00:00:00	00000000001	F	\N
\.
COPY public.service_orders (id, customer_device_id, code, problem) FROM stdin;
44	30	OS-0044	Nao liga
\.
EOF
FAKE_EXEC_DUMP="$DUMP_AMP" FAKE_PG_DUMP="$DUMP_AMP" \
  FAKE_CUSTOMER_NAMES="$(printf '12\tSilva & Filhos')" FAKE_DOCKER_PORT="127.0.0.1:5545" \
  db_snapshot_save lote_e "$SCENARIO" "$ENV_AMP" 2>"$TMP/stderr" || fail "save com nome '&' deveria retornar 0"
grep -q "^\[snapshot\] salvo (lote_e" "$TMP/stderr" || fail "nome com '&' corrompeu o probe: $(cat "$TMP/stderr")"
published 1
ok "'Silva & Filhos' preservado no probe; dump válido publicado"

echo
echo "== chamada direta sob set -e: dump recusado e .env sem IDs =="
rm -f "$TMP/cache"/*
FAKE_EXEC_DUMP="$DUMP_OTHER" FAKE_PG_DUMP="$DUMP_OTHER" \
  FAKE_CUSTOMER_NAMES="$(printf '12\tRenata Lote E')" FAKE_DOCKER_PORT="127.0.0.1:5545" \
  db_snapshot_save lote_e "$SCENARIO" "$ENV_FILE" 2>"$TMP/stderr"
grep -q "AVISO: pg_dump não contém os dados do cenário" "$TMP/stderr" || fail "aviso ausente: $(cat "$TMP/stderr")"
published 0
ENV_NO_IDS="$TMP/scenario-no-ids.env"
cat >"$ENV_NO_IDS" <<'EOF'
WILLIAM_GROUP=12-30_31
XAVIER_CURRENT_ORDER_CODE=OS-0047
EOF
FAKE_EXEC_DUMP="$DUMP_OK" FAKE_PG_DUMP="$DUMP_OK" \
  FAKE_CUSTOMER_NAMES="" FAKE_DOCKER_PORT="127.0.0.1:5545" \
  db_snapshot_save lote_e "$SCENARIO" "$ENV_NO_IDS" 2>"$TMP/stderr"
grep -q "não registra nenhum ID de cenário" "$TMP/stderr" || fail "aviso de .env sem IDs ausente: $(cat "$TMP/stderr")"
published 0
ok "db_snapshot_save direto sob set -e retorna 0 sem publicar"

echo
echo "== dump válido: publica .sql e .env =="
rm -f "$TMP/cache"/*
: >"$LOG"
save "$DUMP_OK" "$(printf '12\tRenata Lote E')" "127.0.0.1:5555" || fail "save deveria retornar 0"
published 1
[[ -s "$DB_SNAPSHOT_SQL" && -s "$DB_SNAPSHOT_ENV" ]] || fail "par .sql + .env não publicado"
ok ".sql e .env publicados em $DB_SNAPSHOT_DIR"
echo "OK: $CHECKS verificações do db-snapshot passaram."
