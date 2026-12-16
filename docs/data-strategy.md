# Estratégia de Dados, Cenários e Migrations (Flyway)

Este guia orienta como planejar, criar e manter a massa SQL em `workshop-e2e-stack/db/sql/`.

---

## 1. Princípio: Base Espelha a Tag de Produção

- Os arquivos commitados em `db/sql/00_*.sql .. 03_*.sql` **sempre acompanham o schema da última tag em produção**, registrada em `workshop-e2e-stack/db/metadata.env` (`PROD_TAG` e `LAST_MIGRATION`).
- A pasta `db/sql/scenarios/` contém **deltas opcionais** aplicados *em cima* da base para testes específicos (paginação com >25 registros, bloqueios de status, edge cases pesados).
- Todos os SQLs devem finalizar com `SELECT setval(pg_get_serial_sequence(...))` nas tabelas com ID explícito, garantindo que novos `POST`s da API não colidam com IDs semeados.

---

## 2. Planejamento de Massa por Feature

Antes de escrever ou rodar um teste E2E, mapeie os dados necessários nas 3 categorias:

### A. Caminho Feliz (Happy Path)
- Cadastros completos com relacionamentos válidos (`customers` + `phones` + `brands_models_types` + `technicians` + `customer_devices` + `service_orders`).
- Aparelho físico (`customer_devices`) sempre criado antes da OS: desde a V26 `service_orders.id_customer_device` é `NOT NULL` e o trigger da V20 não existe mais, então toda massa de OS insere o aparelho primeiro e aponta para ele.
- Cobertura de todos os status de domínio (`NOVO`, `EM_ANDAMENTO`, `AGUARDANDO`, `APROVADO`, `NAO_APROVADO`, `PRONTO`, `ENTREGUE`, `DESCARTADO`).
- Pagamentos válidos (`taxa_orcamento`, `servicos`) e contatos registrados (`ligacao`, `mensagem`, `whatsapp`, `pessoalmente`).

### B. Caminho Triste (Sad Path)
- **Auth:**
  - Chave revogada (`active=false`, `E2E_REVOKED_API_KEY`) → `401`.
  - Chave `SERVICE` já vinculada a outro dispositivo (`bound_device_id != null`, `E2E_SERVICE_BOUND_API_KEY`) → `409 auth.api_key.device.bound`.
  - Nota: no backend, `Role` só possui `ADMIN` e `SERVICE` e ambos acessam `/v1/**`; use `proxy-mode.sh 403html` / `403json` para testar respostas `403`.
- **Regras de negócio / validação:**
  - CPF duplicado, campos obrigatórios vazios, valor de pagamento `<= 0` ou acima do saldo, bloqueio de pagamento em aparelho `NOVO` (`scenarios/device_novo_payment_block.sql`).
- **Infraestrutura / rede (via `proxy.py`):**
  - `502`, `403html` (WAF — não deve deslogar), `403json` (`auth.access.denied` — não deve deslogar), `403revoked` (`auth.invalid.token` — deve deslogar), `refresh400` (`401` em `/v1/*` + `400` em `/api/auth/refresh`).

### C. Edge Cases
- Cliente **sem aparelhos** (ID `4` — `Pedro Henrique Costa`) para validar empty state.
- Cliente com **múltiplos telefones** e **múltiplos aparelhos** (ID `1` — `Ana Beatriz Silva`).
- Valores legados de gênero (`MALE` / `FEMALE` — IDs `3` e `4`) e e-mail `NULL` (ID `3`).
- Nomes com acentuação e cedilha (`João Pedro Oliveira`, `Érica Conceição Araújo`) para validar busca `unaccent` + `pg_trgm`.
- Paginação (`scenarios/pagination_customers.sql` com +30 clientes) para validar `InfiniteScrollListener`.
- Flags combinadas (`has_urgency=true`, `is_revision=true`, pagamento parcial vs quitado em múltiplas parcelas).

---

## 3. Como Lidar com Branches que Alteram Migrations (Flyway)

O Flyway sempre roda automaticamente quando a API sobe (`api-start.sh`). Aproveite isso a seu favor:

```text
[1] Subir API da branch  --->  Flyway aplica V1..V(N+k) no Postgres tmpfs
            |
            v
[2] Rodar db-seed.sh     --->  Compara V(N+k) com db/metadata.env (VN) e emite AVISO
            |
     +------+------+
     |             |
     v             v
Cenário A      Cenário B
(Compatível)   (Quebra INSERT)
```

### Cenário A — Migration Aditiva (nova coluna nullable/default, nova tabela, novo índice)
- Os SQLs base (`00_auth.sql .. 03_devices.sql`) **continuam funcionando sem edição**.
- Crie apenas um **SQL de delta/cenário** (ou query temporária via `scripts/sql.sh`) populando as novas colunas/tabelas necessárias para testar a feature.
- Não altere os SQLs base commitados enquanto a migration não for para produção.

### Cenário B — Migration Incompatível (nova coluna `NOT NULL` sem default, coluna renomeada/removida, nova constraint)
1. Inspecione o schema real criado pelo Flyway:
   ```bash
   bash workshop-e2e-stack/scripts/sql.sh --schema <tabela_afetada>
   ```
2. Crie um **SQL temporário de override** na sessão (ou em `.runs/branch-seed.sql`, que é ignorado pelo git) ajustado ao schema da branch, sem sobrescrever os SQLs base commitados de produção.
3. Ao voltar para uma branch com schema mais antigo, **recrie o banco** para limpar o `flyway_schema_history`:
   ```bash
   bash workshop-e2e-stack/scripts/api-stop.sh
   bash workshop-e2e-stack/scripts/db-recreate.sh
   ```

---

## 4. Ritual de Atualização quando uma Nova Tag vai para Produção

Sempre que uma nova tag de produção (`vX.Y.Z`) incluir novas migrations:

1. Suba o banco limpo e a API apontando para a nova tag:
   ```bash
   bash workshop-e2e-stack/scripts/db-recreate.sh
   bash workshop-e2e-stack/scripts/api-start.sh --ref vX.Y.Z
   ```
2. Inspecione as tabelas alteradas com `bash workshop-e2e-stack/scripts/sql.sh --schema <tabela>`.
3. Atualize `workshop-e2e-stack/db/metadata.env` (`PROD_TAG=vX.Y.Z`, `LAST_MIGRATION=<N>`).
4. Atualize `workshop-e2e-stack/db/sql/00_*.sql .. 03_*.sql` (e cenários afetados) para cobrir o novo schema.
5. Valide com `bash workshop-e2e-stack/scripts/db-seed.sh --reset` + grupos aplicáveis do Patrol e commite as alterações em `workshop-e2e-stack/`.
