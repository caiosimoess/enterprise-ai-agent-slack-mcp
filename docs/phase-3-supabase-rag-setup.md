# Fase 3 — Setup: RAG Híbrido + Memória Persistente com Supabase (`pgvector`)

Este guia configura a camada persistente de **Hybrid Search** (`pgvector` HNSW + PostgreSQL Full-Text Search + Reciprocal Rank Fusion), memória persistente de threads do Slack (`n8n_chat_histories`), auditoria de RAG (`rag_audit_logs`) e keep-alive do Free Tier.

## Arquitetura Resumida

- **Banco:** Supabase PostgreSQL em **`eu-west-1` (West EU — Ireland / Dublin)**.
- **Embeddings:** `gemini-embedding-001` via REST (`embedContent`) com **MRL `outputDimensionality: 1536`**, `taskType` assimétrico (`RETRIEVAL_DOCUMENT` na ingestão / `RETRIEVAL_QUERY` na busca) e **normalização L2 explícita**.
- **Chunking:** Markdown-aware (`##` / `###`), mantendo tabelas e blocos de código íntegros, com cabeçalho contextual e hash SHA-256 em JS puro (compatível com `N8N_RUNNERS_ENABLED=true`).
- **Ingestão Idempotente:** remove chunks antigos por `doc_id` e realiza upsert por `(doc_id, chunk_index)`.
- **Memória Persistente:** `Postgres Chat Memory` (`n8n_chat_histories`) no lugar da memória em RAM.
- **Keep-Alive:** ping automático a cada 3 dias para evitar pausa do Free Tier (7 dias sem atividade).

---

## 1. Criar Projeto no Supabase (`eu-west-1` — Dublin)

1. Acesse [supabase.com](https://supabase.com) e crie um novo projeto.
2. Em **Region**, selecione **West EU (Ireland) — `eu-west-1`**.
3. Defina uma senha forte para o banco e guarde-a em local seguro (gerenciador de senhas).
4. Aguarde o provisionamento concluir.

---

## 2. Executar o Schema SQL

1. No painel do Supabase, abra **SQL Editor**.
2. Copie todo o conteúdo de [01-supabase-rag-schema.sql](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/scripts/01-supabase-rag-schema.sql) e execute (**Run**).
3. Confirme que as 3 tabelas foram criadas com RLS habilitado:
   - `public.kb_documents` (índice HNSW `vector(1536)` + GIN `fts` + GIN `metadata`)
   - `public.n8n_chat_histories`
   - `public.rag_audit_logs`
4. Confirme que as 2 funções existem: `public.hybrid_search_documents` e `public.match_documents`.

---

## 3. Criar a Credencial Postgres no n8n (Session Pooler IPv4)

> **Importante:** Use **Session Pooler (IPv4, porta `5432`)**, **não** a *Direct Connection* (IPv6-only). Em Docker local e no GCP Free Tier (`e2-micro`), a conexão direta IPv6 costuma falhar com `ENETUNREACH`.

1. No Supabase, clique em **Connect** (topo da tela) → aba **Connection string** → selecione **Session pooler**.
2. Anote:
   - **Host:** ex. `aws-0-eu-west-1.pooler.supabase.com`
   - **Port:** `5432`
   - **Database:** `postgres`
   - **User:** ex. `postgres.<project-ref>`
   - **Password:** a senha definida na criação do projeto
3. No n8n → **Credentials** → **Add credential** → **Postgres**:
   - Preencha os campos acima.
   - Em **SSL**, selecione **`Require`** (recomendado/exigido pelo pooler do Supabase).
   - Clique em **Save** e valide o teste de conexão verde.

*(Sua credencial **`Google Gemini(PaLM) API`** já criada na fase anterior será reutilizada automaticamente pelos nós HTTP Request de embedding via `predefinedCredentialType`.)*

---

## 4. Importar e Conectar os Workflows

Os arquivos JSON ficam montados em `/data/workflows/` dentro do container e também podem ser importados pela UI do n8n (**Workflows → Import from File**):

1. Importe [02-rag-kb-ingestion.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/02-rag-kb-ingestion.json):
   - Vincule a credencial **Google Gemini(PaLM) API** no nó `Generate Gemini Embedding (1536d)`.
   - Vincule a credencial **Postgres** nos nós `Delete Existing Doc Chunks (Idempotent)` e `Upsert Chunk into Supabase`.
   - Salve (deixe inativo — execução manual ou agendada).

2. Importe [03-rag-hybrid-search-tool.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/03-rag-hybrid-search-tool.json):
   - Vincule a credencial **Google Gemini(PaLM) API** no nó `Embed Query (Gemini 1536d)`.
   - Vincule a credencial **Postgres** nos nós `Hybrid Search (pgvector + FTS RRF)` e `Write RAG Audit Log`.
   - Salve e **ative** o workflow. Copie o **ID** dele da URL (`/workflow/<ID>`).

3. Atualize/re-importe [01-slack-gemini-agent.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/01-slack-gemini-agent.json):
   - Vincule **Slack API** em `Slack Trigger` e `Reply in Slack Thread`.
   - Vincule **Google Gemini(PaLM) API** em `Google Gemini Chat Model`.
   - Vincule **Postgres** em `Postgres Chat Memory`.
   - No nó `Search Knowledge Base`, selecione o workflow **`03 - RAG Hybrid Search Tool (Supabase pgvector)`** (substituindo `REPLACE_WITH_03_RAG_HYBRID_SEARCH_WORKFLOW_ID`).
   - Salve e **ative** o workflow.

4. Importe [04-supabase-keepalive.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/04-supabase-keepalive.json):
   - Vincule a credencial **Postgres** em `Ping Supabase Postgres`.
   - Salve e **ative** o workflow.

---

## 5. Executar a Ingestão Inicial

1. Abra **`02 - RAG KB Ingestion (Supabase pgvector)`** e clique em **Test workflow** / **Execute workflow**.
   - O glob `/data/docs/*kb*.md` garante que apenas documentos de Knowledge Base (como [sample-kb-doc.md](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/docs/sample-kb-doc.md)) sejam indexados — guias de setup como este arquivo são ignorados automaticamente.
2. No nó final `Summarize Ingestion`, confirme `status: "completed"` e `embedding_dimensions: 1536`.
3. Valide no SQL Editor do Supabase:

```sql
SELECT doc_id, classification, count(*) AS chunks
FROM public.kb_documents
GROUP BY doc_id, classification;

-- Teste rápido de idempotência: rode o workflow 02 novamente e confirme que a contagem não duplica!
```

---

## 6. Checklist de Testes End-to-End no Slack

Envie as 5 mensagens abaixo mencionando o bot no Slack e confirme o comportamento:

1. **Busca híbrida por código exato (`P1` / `BP-KB-001`):**
   - *"Qual é o SLA de primeira resposta e resolução para incidentes P1 no `BP-KB-001`?"*
   - Esperado: `15 minutes (24/7)` e `4 hours`, citando `BP-KB-001` e `Section 3`, mencionando escalação para `VP of IT & Security` após `30 minutes`.

2. **Tabela de aprovação preservada (`$1,500`):**
   - *"Quem precisa aprovar uma despesa de US$ 1,800 e qual é o SLA?"*
   - Esperado: `VP of Finance` (após endosso do `Practice Lead`), SLA `5 business days`, citando `BP-KB-001` e `Section 5.1`.

3. **Pergunta em Português sobre KB em Inglês (cross-lingual):**
   - *"Como faço para resetar minha senha ou MFA do Okta?"*
   - Esperado: resposta em **português** com os passos de `sso.brightpathconsulting.example` e `#ask-it-support` (`[Okta MFA Reset]`), citando `BP-KB-001` e `Section 7-Q1`.

4. **Persistência de memória após restart:**
   - Em uma thread, pergunte *"Qual é a janela de almoço/foco sem reuniões na quarta?"* e depois reinicie o container (`docker compose restart n8n`).
   - Na **mesma thread**, pergunte *"E se houver um incidente P1 nesse horário?"*.
   - Esperado: o agente mantém o contexto da conversa (carregado de `public.n8n_chat_histories`).

5. **Guardrail anti-alucinação + Auditoria:**
   - *"Qual é a política de reembolso para academia e aulas de inglês?"*
   - Esperado: agente declara claramente que não está coberto na Knowledge Base e direciona para `#ops-helpdesk`, sem inventar valores.
   - Em seguida, rode no SQL Editor do Supabase:

```sql
SELECT created_at, session_id, query_text, retrieved_doc_ids, retrieved_sections,
       round(top_rrf_score::numeric, 4) AS top_rrf,
       round(top_semantic_similarity::numeric, 4) AS top_sim,
       result_count, latency_ms
FROM public.rag_audit_logs
ORDER BY created_at DESC
LIMIT 10;
```
