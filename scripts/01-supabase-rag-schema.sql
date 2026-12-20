-- ==============================================================================
-- Enterprise AI Agent: Phase 3 — Supabase (pgvector) RAG + Persistent Memory
-- Target region: West EU (Ireland / eu-west-1 — Dublin)
--
-- Features:
--   1. public.kb_documents       — 1536d Gemini embeddings + dual-config FTS (english + simple)
--   2. public.n8n_chat_histories — Persistent Slack thread memory for n8n Postgres Chat Memory
--   3. public.rag_audit_logs     — Retrieval observability & latency/score audit trail
--   4. Row Level Security (RLS)  — Enabled on all tables (blocks unauthenticated anon access)
--   5. public.hybrid_search_documents(...) — pgvector HNSW + Postgres FTS + RRF fusion
--   6. public.match_documents(...)         — Standard n8n Supabase Vector Store compatibility
--
-- Safe to re-run (idempotent DDL where supported).
-- ==============================================================================

-- 1. Enable pgvector extension & dedicated n8n schema (for Cloud Run DB_TYPE=postgresdb)
CREATE EXTENSION IF NOT EXISTS vector;
CREATE SCHEMA IF NOT EXISTS n8n;

-- 2. Knowledge Base documents & chunks
CREATE TABLE IF NOT EXISTS public.kb_documents (
  id BIGSERIAL PRIMARY KEY,
  doc_id TEXT NOT NULL,
  version TEXT NOT NULL DEFAULT '1.0',
  source_file TEXT NOT NULL,
  section_id TEXT NOT NULL,
  section_title TEXT NOT NULL,
  classification TEXT NOT NULL DEFAULT 'Internal',
  chunk_index INT NOT NULL,
  content TEXT NOT NULL,
  content_hash TEXT NOT NULL,
  metadata JSONB NOT NULL DEFAULT '{}'::jsonb,
  fts TSVECTOR GENERATED ALWAYS AS (
    to_tsvector('english', coalesce(section_title, '') || ' ' || coalesce(content, '')) ||
    to_tsvector('simple', coalesce(doc_id, '') || ' ' || coalesce(section_id, '') || ' ' || coalesce(section_title, '') || ' ' || coalesce(content, ''))
  ) STORED,
  embedding vector(1536) NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE (doc_id, chunk_index)
);

-- HNSW cosine index for 1536-dim MRL-truncated Gemini embeddings (within pgvector 2000-dim cap)
CREATE INDEX IF NOT EXISTS kb_documents_embedding_hnsw_idx
  ON public.kb_documents
  USING hnsw (embedding vector_cosine_ops)
  WITH (m = 16, ef_construction = 64);

-- Full-text search index (GIN)
CREATE INDEX IF NOT EXISTS kb_documents_fts_gin_idx
  ON public.kb_documents
  USING gin (fts);

-- JSONB metadata containment filter index (GIN)
CREATE INDEX IF NOT EXISTS kb_documents_metadata_gin_idx
  ON public.kb_documents
  USING gin (metadata);

-- Document ID + Classification filter index (B-tree)
CREATE INDEX IF NOT EXISTS kb_documents_doc_classification_idx
  ON public.kb_documents (doc_id, classification);

-- 3. Persistent Slack thread memory (compatible with @n8n/n8n-nodes-langchain.memoryPostgresChat)
CREATE TABLE IF NOT EXISTS public.n8n_chat_histories (
  id SERIAL PRIMARY KEY,
  session_id VARCHAR(255) NOT NULL,
  message JSONB NOT NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS n8n_chat_histories_session_id_id_idx
  ON public.n8n_chat_histories (session_id, id);

-- 4. RAG Retrieval Audit & Observability Logs
CREATE TABLE IF NOT EXISTS public.rag_audit_logs (
  id BIGSERIAL PRIMARY KEY,
  session_id TEXT,
  query_text TEXT NOT NULL,
  retrieved_doc_ids TEXT[] NOT NULL DEFAULT '{}',
  retrieved_sections TEXT[] NOT NULL DEFAULT '{}',
  top_rrf_score DOUBLE PRECISION,
  top_semantic_similarity DOUBLE PRECISION,
  result_count INT NOT NULL DEFAULT 0,
  latency_ms INT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS rag_audit_logs_created_at_idx
  ON public.rag_audit_logs (created_at DESC);

CREATE INDEX IF NOT EXISTS rag_audit_logs_session_id_idx
  ON public.rag_audit_logs (session_id);

-- 5. Security: Enable Row Level Security on all tables
-- Note: Without permissive policies, anon/authenticated PostgREST roles are denied by default.
--       The backend Postgres role and Supabase service_role bypass RLS.
ALTER TABLE public.kb_documents ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.n8n_chat_histories ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.rag_audit_logs ENABLE ROW LEVEL SECURITY;

-- 6. Hybrid Search RPC (pgvector cosine + Postgres FTS + Reciprocal Rank Fusion)
CREATE OR REPLACE FUNCTION public.hybrid_search_documents (
  query_text TEXT,
  query_embedding vector(1536),
  match_count INT DEFAULT 5,
  full_text_weight DOUBLE PRECISION DEFAULT 1.0,
  semantic_weight DOUBLE PRECISION DEFAULT 1.0,
  rrf_k INT DEFAULT 50,
  allowed_classifications TEXT[] DEFAULT ARRAY['Public', 'Internal'],
  min_semantic_similarity DOUBLE PRECISION DEFAULT 0.35,
  filter JSONB DEFAULT '{}'::jsonb
)
RETURNS TABLE (
  id BIGINT,
  doc_id TEXT,
  version TEXT,
  section_id TEXT,
  section_title TEXT,
  classification TEXT,
  source_file TEXT,
  content TEXT,
  metadata JSONB,
  semantic_similarity DOUBLE PRECISION,
  fts_rank DOUBLE PRECISION,
  rrf_score DOUBLE PRECISION
)
LANGUAGE sql
STABLE
SET search_path = public, extensions
AS $$
  WITH query_terms AS (
    SELECT (
      plainto_tsquery('english', coalesce(query_text, '')) ||
      plainto_tsquery('simple', coalesce(query_text, ''))
    ) AS tsq
  ),
  filtered_docs AS (
    SELECT d.*
    FROM public.kb_documents d
    WHERE d.classification = ANY(allowed_classifications)
      AND d.metadata @> coalesce(filter, '{}'::jsonb)
  ),
  semantic AS (
    SELECT
      fd.id,
      (1.0 - (fd.embedding <=> query_embedding))::double precision AS semantic_similarity,
      ROW_NUMBER() OVER (ORDER BY fd.embedding <=> query_embedding ASC) AS rank_ix
    FROM filtered_docs fd
    ORDER BY fd.embedding <=> query_embedding ASC
    LIMIT GREATEST(match_count, 5) * 4
  ),
  full_text AS (
    SELECT
      fd.id,
      ts_rank_cd(fd.fts, qt.tsq)::double precision AS fts_rank,
      ROW_NUMBER() OVER (ORDER BY ts_rank_cd(fd.fts, qt.tsq) DESC) AS rank_ix
    FROM filtered_docs fd
    CROSS JOIN query_terms qt
    WHERE qt.tsq <> ''::tsquery
      AND fd.fts @@ qt.tsq
    ORDER BY ts_rank_cd(fd.fts, qt.tsq) DESC
    LIMIT GREATEST(match_count, 5) * 4
  ),
  fused AS (
    SELECT
      COALESCE(s.id, ft.id) AS doc_row_id,
      s.semantic_similarity AS sem_sim,
      ft.fts_rank AS ft_rank,
      s.rank_ix AS sem_rank,
      ft.rank_ix AS ft_rank_ix,
      (
        COALESCE(full_text_weight / (rrf_k + ft.rank_ix), 0.0) +
        COALESCE(semantic_weight / (rrf_k + s.rank_ix), 0.0)
      )::double precision AS rrf_score
    FROM semantic s
    FULL OUTER JOIN full_text ft ON s.id = ft.id
  )
  SELECT
    d.id,
    d.doc_id,
    d.version,
    d.section_id,
    d.section_title,
    d.classification,
    d.source_file,
    d.content,
    d.metadata,
    COALESCE(f.sem_sim, (1.0 - (d.embedding <=> query_embedding))::double precision) AS semantic_similarity,
    COALESCE(f.ft_rank, 0.0::double precision) AS fts_rank,
    f.rrf_score
  FROM fused f
  INNER JOIN public.kb_documents d ON d.id = f.doc_row_id
  WHERE f.ft_rank_ix IS NOT NULL
     OR f.sem_sim >= min_semantic_similarity
  ORDER BY f.rrf_score DESC, semantic_similarity DESC
  LIMIT GREATEST(match_count, 1);
$$;

-- 7. Compatibility wrapper for n8n native Supabase Vector Store node
CREATE OR REPLACE FUNCTION public.match_documents (
  query_embedding vector(1536),
  match_count INT DEFAULT 5,
  filter JSONB DEFAULT '{}'::jsonb
)
RETURNS TABLE (
  id BIGINT,
  content TEXT,
  metadata JSONB,
  similarity DOUBLE PRECISION
)
LANGUAGE sql
STABLE
SET search_path = public, extensions
AS $$
  SELECT
    d.id,
    d.content,
    d.metadata,
    (1.0 - (d.embedding <=> query_embedding))::double precision AS similarity
  FROM public.kb_documents d
  WHERE d.metadata @> coalesce(filter, '{}'::jsonb)
  ORDER BY d.embedding <=> query_embedding ASC
  LIMIT GREATEST(match_count, 1);
$$;
