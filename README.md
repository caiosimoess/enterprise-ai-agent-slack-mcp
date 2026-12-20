# Enterprise AI Support Co-Pilot — Hybrid RAG & Google Workspace MCP Server

![Cost](https://img.shields.io/badge/cost-%240%2Fmonth%20Free%20Tier-2ea44f)
![Orchestration](https://img.shields.io/badge/n8n-self--hosted%20%2B%20MCP-ea4b71)
![Vector DB](https://img.shields.io/badge/Supabase-pgvector%20%28eu--west--1%29-3ecf8e)
![LLM](https://img.shields.io/badge/Google-Gemini%20%2B%20MRL%201536d-4285f4)
![Protocol](https://img.shields.io/badge/MCP-httpStreamable%20%2B%20Bearer-111827)

**BrightPath Co-Pilot** is a production-minded internal Enterprise AI Support Agent built for Slack. It combines **Hybrid Retrieval-Augmented Generation (RAG)** on **Supabase `pgvector` (`eu-west-1` Dublin)**, **persistent thread memory**, **retrieval audit logging**, and a **Streamable HTTP Model Context Protocol (MCP) Server** for **Google Workspace** (Drive, Gmail, and Calendar) — all operating on a **`$0/month` Free Tier stack**.

> Built as a reference architecture demonstrating modern AI engineering practices: Reciprocal Rank Fusion (RRF), Matryoshka embeddings with explicit L2 normalisation, Markdown-aware idempotent ingestion, EU data residency with Row Level Security (RLS), least-privilege MCP tooling, Human-in-the-Loop guardrails, and deterministic prompt engineering.

---

## System Architecture

```mermaid
flowchart LR
    Slack["Slack Workspace (@BrightPath Co-Pilot)"] -->|"Event Subscription (HTTPS)"| Agent["n8n Workflow 01: Slack AI Agent"]
    Agent -->|"ai_languageModel"| Gemini["Google Gemini (gemini-3.5-flash-lite)"]
    Agent -->|"ai_memory (Session Pooler IPv4)"| ChatMem[("Supabase eu-west-1: n8n_chat_histories")]
    Agent -->|"ai_tool (Sub-Workflow)"| Search["n8n Workflow 03: Hybrid Search Tool"]
    Search -->|"RETRIEVAL_QUERY (1536d + L2 norm)"| Embed["Gemini Embedding API (gemini-embedding-001)"]
    Search -->|"RPC: hybrid_search_documents"| KB[("Supabase eu-west-1: kb_documents")]
    Search -->|"Audit Trail"| Audit[("Supabase eu-west-1: rag_audit_logs")]

    Docs["/data/docs/*kb*.md (Read-Only)"] --> Ingest["n8n Workflow 02: KB Ingestion"]
    Ingest -->|"RETRIEVAL_DOCUMENT (1536d + L2 norm)"| Embed
    Ingest -->|"Idempotent Delete + Upsert"| KB

    KeepAlive["n8n Workflow 04: Keep-Alive (3d)"] -->|"SELECT 1"| KB

    Agent -->|"ai_tool (httpStreamable + Bearer Auth)"| MCP["n8n Workflow 05: Google Workspace MCP Server"]
    ExtMCP["External MCP Clients (Claude Desktop / Cursor)"] -->|"HTTPS + Bearer Auth"| MCP
    MCP -->|"OAuth2 (Read-Only Search)"| Drive["Google Drive API"]
    MCP -->|"OAuth2 (Read + Draft-Only)"| Gmail["Gmail API"]
    MCP -->|"OAuth2 (List + Create)"| Cal["Google Calendar API"]
```

---

## Key Engineering Highlights

### 1. Hybrid Search with Reciprocal Rank Fusion (`pgvector` + FTS)
Pure vector search often misses exact policy IDs, SLA tiers, or product codes (`BP-KB-001`, `P1`, `Okta SSO`, `$1,500`). [`scripts/01-supabase-rag-schema.sql`](scripts/01-supabase-rag-schema.sql) implements **`public.hybrid_search_documents(...)`** combining:
- **Dense Semantic Retrieval:** `pgvector` HNSW cosine index (`m = 16, ef_construction = 64`).
- **Sparse Lexical Retrieval:** PostgreSQL generated `tsvector` column combining `'english'` (stemming) and `'simple'` (exact code/token preservation) configurations with a GIN index.
- **Rank Fusion & Noise Rejection:** `FULL OUTER JOIN` scored with **Reciprocal Rank Fusion (`k = 50`)**, filtering out low-relevance semantic noise when `fts_rank` is absent and cosine similarity falls below **`0.35`**.
- **Access-Control Metadata Filtering:** Filters by `classification = ANY(allowed_classifications)` (defaulting to `['Public', 'Internal']` so `Restricted` content is excluded) plus JSONB containment (`metadata @> filter`).

### 2. Asymmetric MRL Embeddings (`1536d`) & Mandatory L2 Normalisation
Both ingestion and search call `gemini-embedding-001` via REST (`embedContent`) with **Matryoshka Representation Learning (MRL)** configured to **`outputDimensionality: 1536`**:
- Fits natively inside `pgvector`'s 2,000-dimension HNSW cap while halving memory and storage compared to `3072d`.
- Uses asymmetric `taskType`: `RETRIEVAL_DOCUMENT` (with document/section `title`) at ingestion time and `RETRIEVAL_QUERY` at search time.
- Performs explicit **L2 normalisation** in JavaScript on every truncated MRL vector (required by Google's `gemini-embedding-001` specification for outputs below `3072` dimensions).

### 3. Markdown-Aware Structural Chunking & Idempotent Ingestion
[`workflows/02-rag-kb-ingestion.json`](workflows/02-rag-kb-ingestion.json) avoids naive fixed-character splitting:
- Splits structurally along `##` and `###` headings (tracking code fences so embedded hashes are never misread as headings).
- Keeps **Markdown tables** and **fenced code blocks** atomic so policy matrices (e.g., SLA tiers and expense approval thresholds) are never severed mid-table.
- Prepends contextual headers (`[Document: BP-KB-001 v2.4 | Section 5.1: ... | Classification: Internal]`) to each chunk so isolated passages retain document identity and support exact citations.
- Computes **pure-JS SHA-256** hashes (zero Node.js `crypto` builtin dependency, fully compatible with `N8N_RUNNERS_ENABLED=true`).
- Performs race-free per-`doc_id` deletion followed by parameterised `INSERT ... ON CONFLICT (doc_id, chunk_index) DO UPDATE`, ensuring repeated runs never duplicate chunks.

### 4. Streamable HTTP MCP Server & Human-in-the-Loop Guardrails
[`workflows/05-google-workspace-mcp-server.json`](workflows/05-google-workspace-mcp-server.json) exposes a standards-compliant MCP Server (`httpStreamable` transport, protected by **Bearer Auth**) with 5 least-privilege tools:
- **Google Drive:** `Search Google Drive Files` — read-only search (limit 10).
- **Gmail:** `Search Gmail Messages` — read-only search (limit 5); `Create Gmail Draft` — **draft-only** (`resource: "draft"`, `operation: "create"`). No `send` tool is exposed, enforcing mandatory human review (`BP-KB-001` Section 6.4).
- **Google Calendar:** `List Calendar Events` — availability check (limit 15); `Create Calendar Event` — enforces `BP-KB-001` Section 4.3 (25/50-minute buffer rule, title conventions, bulleted agenda).
- **Deterministic Date & Focus-Block Hard Gate:** Lightweight LLMs can miscalculate weekdays from raw ISO strings and prematurely trigger write tools. The `Normalize Slack Event` node in [`workflows/01-slack-gemini-agent.json`](workflows/01-slack-gemini-agent.json) injects a deterministic 10-day calendar table generated via `Intl.DateTimeFormat`, explicitly tagging Wednesdays with `[NO-MEETING FOCUS BLOCK 09:00-12:00]`, paired with a prompt hard gate forbidding `Create Calendar Event` without explicit override confirmation (or `P1` escalation).

### 5. Security, EU Data Residency & Observability
- **GDPR-Conscious Region:** Supabase PostgreSQL hosted in **`eu-west-1` (West EU — Ireland / Dublin)**.
- **IPv4 Pooler Resilience:** Connects via Supabase **Session Pooler (IPv4, port `5432`, SSL required)** to avoid IPv6 `ENETUNREACH` failures inside Docker and cloud Free Tier VMs.
- **Database Hardening:** **Row Level Security (RLS)** enabled on all three tables (`kb_documents`, `n8n_chat_histories`, `rag_audit_logs`), blocking unauthenticated `anon` PostgREST access by default, plus explicit `SET search_path = public, extensions` on RPC functions.
- **Zero `$env` Exposure & Restricted File Access:** n8n workflows avoid `$env` expressions and restrict disk reads strictly via `N8N_RESTRICT_FILE_ACCESS_TO=/home/node/.n8n-files;/data/docs` (mounted read-only).
- **RAG Audit Trail:** Every retrieval logs `session_id`, `query_text`, `retrieved_doc_ids`, `retrieved_sections`, `top_rrf_score`, `top_semantic_similarity`, `result_count`, and `latency_ms` into `public.rag_audit_logs`.

---

## Zero-Cost Stack (`$0/month`)

| Layer | Technology | Tier / Limits |
| :--- | :--- | :--- |
| **Orchestration & MCP** | n8n (Docker self-hosted) | Community Edition — unlimited workflows |
| **Vector DB, Memory & Logs** | Supabase (`pgvector` + Postgres, `eu-west-1`) | Free Plan — 500 MB DB, Session Pooler IPv4; 3-day keep-alive workflow prevents 7-day auto-pause |
| **LLM & Embeddings** | `gemini-3.5-flash-lite` + `gemini-embedding-001` | Google AI Studio Free Tier (with automatic retries) |
| **Workspace Integration** | Google Drive, Gmail & Calendar APIs | Google Cloud OAuth2 (`Testing` mode) — free |
| **Chat Interface** | Slack App (`app_mention` Event Subscriptions) | Slack Free Plan |
| **Local HTTPS Tunnel** | ngrok (static free domain) or Cloudflare Tunnel | Free Tier |
| **Planned Cloud Hosting** | GCP Compute Engine (`e2-micro` + 2 GB swap) | GCP Always Free (eligible US regions, standard disk) |

---

## Repository Structure

```text
.
├── .env.example                                   # Environment variable template (GCP e2-micro ready)
├── docker/
│   ├── Caddyfile                                  # Reverse proxy with automatic TLS & unbuffered MCP streaming
│   ├── Dockerfile.cloudrun                        # Serverless image for Google Cloud Run (Supabase Postgres backend)
│   ├── docker-compose.yml                         # Hardened n8n container with read-only docs/workflows mounts
│   └── docker-compose.prod.yml                    # Production override (Caddy + log rotation for GCP e2-micro)
├── docs/
│   ├── slack-app-manifest.yaml                    # One-click Slack App manifest (minimal bot scopes)
│   ├── sample-kb-doc.md                           # BrightPath Consulting internal handbook (BP-KB-001 v2.4)
│   ├── phase-3-supabase-rag-setup.md              # Step-by-step Supabase pgvector + RAG setup guide
│   ├── phase-4-google-workspace-mcp-setup.md      # Step-by-step Google OAuth2 + MCP Server setup guide
│   ├── phase-5-cloud-run-deploy.md                # Serverless deployment guide for Google Cloud Run (Free Tier)
│   └── phase-5-gcp-always-free-deploy.md          # 24/7 deployment guide for GCP Always Free (e2-micro)
├── scripts/
│   ├── 01-supabase-rag-schema.sql                 # Idempotent Postgres DDL, indexes, RLS & hybrid search RPC
│   └── gcp-vm-bootstrap.sh                        # Idempotent Ubuntu 24.04 bootstrap (2 GB swap, Docker, UFW)
└── workflows/
    ├── 01-slack-gemini-agent.json                 # Main Slack agent (RAG + Postgres memory + MCP client)
    ├── 02-rag-kb-ingestion.json                   # Markdown-aware chunking, MRL embeddings & idempotent upsert
    ├── 03-rag-hybrid-search-tool.json             # Reusable hybrid search sub-workflow with audit logging
    ├── 04-supabase-keepalive.json                 # Scheduled 3-day ping for Supabase Free Tier
    └── 05-google-workspace-mcp-server.json        # Streamable HTTP MCP Server (5 Google Workspace tools)
```

---

## Quick Start

1. **Bootstrap local n8n**
   ```bash
   cp .env.example .env
   openssl rand -hex 32   # Paste into N8N_ENCRYPTION_KEY in .env
   # Set WEBHOOK_URL and N8N_EDITOR_BASE_URL to your HTTPS tunnel URL (trailing slash)
   docker compose -f docker/docker-compose.yml up -d
   ```

2. **Provision Supabase (`eu-west-1` — Dublin)**
   - Create a free Supabase project in **West EU (Ireland)** and run [`scripts/01-supabase-rag-schema.sql`](scripts/01-supabase-rag-schema.sql) in the SQL Editor.
   - Add a **Postgres** credential in n8n using the **Session Pooler (IPv4, port `5432`, SSL `Require`)**.

3. **Configure Slack & Google APIs**
   - Create the Slack App using [`docs/slack-app-manifest.yaml`](docs/slack-app-manifest.yaml) and connect your `Slack API` and `Google Gemini(PaLM) API` credentials in n8n.
   - Follow [`docs/phase-4-google-workspace-mcp-setup.md`](docs/phase-4-google-workspace-mcp-setup.md) to enable Drive, Gmail, and Calendar APIs, create the `MCP Bearer Auth` token (`openssl rand -hex 32`), and authorise the three OAuth2 credentials *(tip: sign in via your HTTPS tunnel URL so the n8n session cookie matches the OAuth callback origin)*.

4. **Import, link & publish workflows**
   - Follow [`docs/phase-3-supabase-rag-setup.md`](docs/phase-3-supabase-rag-setup.md) and [`docs/phase-4-google-workspace-mcp-setup.md`](docs/phase-4-google-workspace-mcp-setup.md) to import workflows `01`–`05`, attach credentials, point `Search Knowledge Base` in `01` to sub-workflow `03`, and publish `01`, `03`, `04`, and `05`.

5. **Run initial KB ingestion**
   - Execute [`workflows/02-rag-kb-ingestion.json`](workflows/02-rag-kb-ingestion.json) manually to index [`docs/sample-kb-doc.md`](docs/sample-kb-doc.md) (`25` chunks across Sections `1`–`8`, `7/7` Markdown tables preserved intact).

6. **Deploy to GCP Always Free (optional)**
   - **Option A — Serverless (Google Cloud Run):** Follow [`docs/phase-5-cloud-run-deploy.md`](docs/phase-5-cloud-run-deploy.md) using [`docker/Dockerfile.cloudrun`](docker/Dockerfile.cloudrun) with `DB_TYPE=postgresdb` (`n8n` schema in Supabase) and Cloud Scheduler keep-alive (`$0` external IPv4 cost).
   - **Option B — Always-On VM (`e2-micro`):** Follow [`docs/phase-5-gcp-always-free-deploy.md`](docs/phase-5-gcp-always-free-deploy.md) to run [`scripts/gcp-vm-bootstrap.sh`](scripts/gcp-vm-bootstrap.sh) and launch `n8n` + **Caddy** automatic HTTPS via [`docker/docker-compose.prod.yml`](docker/docker-compose.prod.yml) (no cold starts).

### Connecting External MCP Clients (Claude Desktop / Cursor)

Because workflow `05` implements the standard Streamable HTTP MCP transport, external clients can reuse the exact same authenticated Google Workspace toolset:

```json
{
  "mcpServers": {
    "brightpath-google-workspace": {
      "url": "https://<your-tunnel-domain>/mcp/google-workspace",
      "headers": {
        "Authorization": "Bearer <YOUR_MCP_BEARER_TOKEN>"
      }
    }
  }
}
```

---

## Verified End-to-End Scenarios

All scenarios below have been verified live in Slack (the agent replies in the same language as the user — **English, including British English, or Portuguese**):

| Scenario | Example Prompt | Verified Behaviour |
| :--- | :--- | :--- |
| **Hybrid Search (exact policy code)** | *"What is the first-response and resolution SLA for P1 incidents in `BP-KB-001`?"* | Returns `15 minutes (24/7)` and `4 hours`, citing `BP-KB-001` Section 3 and the 30-minute VP escalation rule. |
| **Intact Table Retrieval** | *"Who needs to approve a $1,800 expense and what is the SLA?"* | Returns `VP of Finance` (after Practice Lead endorsement), `5 business days`, citing `BP-KB-001` Section 5.1. |
| **Cross-Lingual RAG** | *"Como faço para resetar minha senha ou MFA do Okta?"* | Searches English KB, responds in Portuguese citing `BP-KB-001` Section 7-Q1. |
| **Persistent Thread Memory** | Follow-up question after `docker compose restart n8n` | Retains conversation context loaded from `public.n8n_chat_histories`. |
| **Anti-Hallucination & Audit** | *"What is the gym and English-class reimbursement policy?"* | States it is not covered in the KB, routes to `#ops-helpdesk`, and logs the miss in `public.rag_audit_logs`. |
| **MCP — Drive & Gmail Read** | *"Find recent project folders in Drive"* / *"Summarise my latest unread emails"* | Invokes read-only MCP tools and returns structured links/summaries. |
| **MCP — Gmail Draft (HITL)** | *"Draft an email to `client@example.com` about Sprint 4 review for NorthstarHealth"* | Creates a **draft only** with subject `[NorthstarHealth] | Sprint 4 Review | <YYYY-MM-DD>` for human review. |
| **MCP — Calendar SOPs & Hard Gate** | *"Schedule an internal roadmap meeting next Wednesday at 10:00"* | Identifies exact Wednesday date, **blocks** `Create Calendar Event`, cites `BP-KB-001` Section 4.3 Focus Block, and asks for explicit confirmation. Upon confirmation, creates a **25-minute** event (`10:00–10:25`). |

### Inspecting Retrieval Audit Logs

```sql
SELECT created_at, session_id, query_text, retrieved_doc_ids, retrieved_sections,
       round(top_rrf_score::numeric, 4) AS top_rrf,
       round(top_semantic_similarity::numeric, 4) AS top_sim,
       result_count, latency_ms
FROM public.rag_audit_logs
ORDER BY created_at DESC
LIMIT 10;
```

---

## Roadmap

- [x] **Phase 1:** Hardened Docker + n8n infrastructure (`e2-micro` memory profile).
- [x] **Phase 2:** Slack Bot + Gemini Support Agent in threads.
- [x] **Phase 3:** Hybrid RAG (`pgvector` + FTS RRF), MRL `1536d` embeddings, idempotent ingestion, persistent Postgres memory, RLS & audit logging.
- [x] **Phase 4:** Streamable HTTP Google Workspace MCP Server, Human-in-the-Loop drafts, deterministic calendar reference & Focus-Block hard gate.
- [x] **Phase 5B:** 24/7 deployment kit for GCP Always Free (`e2-micro` + 2 GB swap + Caddy automated HTTPS + log rotation).

---

*Note: `BrightPath Consulting` and [`docs/sample-kb-doc.md`](docs/sample-kb-doc.md) are fictional enterprise data created solely for portfolio demonstration.*
