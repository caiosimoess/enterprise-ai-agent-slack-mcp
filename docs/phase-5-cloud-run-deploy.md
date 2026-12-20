# Fase 5C — Deploy Serverless no Google Cloud Run (`$0/mês` Always Free)

Este guia coloca o **BrightPath Co-Pilot** no **Google Cloud Run** (`us-central1`, elegível ao Always Free) com HTTPS automático `*.run.app`, **sem custo de IPv4 externo** e persistindo o estado do n8n no seu **Supabase (`eu-west-1`)** em um schema isolado (`n8n`).

> [!IMPORTANT]
> **Trade-offs do Cloud Run Free Tier (`min-instances=0`):**
> - **Cold start:** após inatividade, o n8n leva ~8–15s para acordar (mitigado com `--cpu-boost`). O Slack exige resposta em até 3s, então na 1ª mensagem fria pode ocorrer reenvio automático do evento.
> - **Keep-alive:** como o container escala para 0, o cron interno do workflow `04` não dispara enquanto dorme — o Passo 5 cria um **Cloud Scheduler** gratuito (até 3 jobs grátis) para acordar o serviço e manter o Supabase ativo.

---

## 1. Criar o Schema `n8n` no Supabase

No **SQL Editor** do Supabase, execute:

```sql
CREATE SCHEMA IF NOT EXISTS n8n;
```

Isso mantém as tabelas internas do n8n (workflows, credenciais criptografadas, execuções) separadas das suas tabelas RAG (`public.kb_documents`, `public.n8n_chat_histories`, `public.rag_audit_logs`).

*(Esse comando também já foi incluído no início de [01-supabase-rag-schema.sql](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/scripts/01-supabase-rag-schema.sql).)*

---

## 2. Preparar Projeto GCP e Alerta de \$1

No terminal com `gcloud` autenticado (substitua `<SEU-PROJECT-ID>`):

```bash
export PROJECT_ID="<SEU-PROJECT-ID>"
gcloud config set project "${PROJECT_ID}"

# Habilitar APIs necessárias
gcloud services enable \
  run.googleapis.com \
  cloudbuild.googleapis.com \
  artifactregistry.googleapis.com \
  cloudscheduler.googleapis.com

# Criar repositório no Artifact Registry em us-central1 (0.5 GB grátis)
gcloud artifacts repositories create n8n \
  --repository-format=docker \
  --location=us-central1 \
  --description="BrightPath n8n Cloud Run image"
```

No [Google Cloud Console](https://console.cloud.google.com) → **Billing → Budgets & alerts → Create Budget**, crie um alerta mensal de **`\$1.00`** (`50%`, `90%`, `100%`).

---

## 3. Build e Deploy no Cloud Run (`us-central1`)

Se estiver no **Cloud Shell**, primeiro clone o repositório (ou faça `git pull`) e entre na pasta do projeto:

```bash
git clone https://github.com/<SEU-USUARIO>/enterprise-ai-agent-slack-mcp.git
cd enterprise-ai-agent-slack-mcp
```

A partir da **raiz do repositório**, faça o build usando [cloudbuild.yaml](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/docker/cloudbuild.yaml) + [Dockerfile.cloudrun](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/docker/Dockerfile.cloudrun):

```bash
# 1. Build da imagem (com docs/ e workflows/ embutidos)
gcloud builds submit --config=docker/cloudbuild.yaml .

# 2. Gerar chave de criptografia para esta instância (salve em local seguro!)
export N8N_KEY=$(openssl rand -hex 32)
echo "GUARDE ESTA CHAVE: ${N8N_KEY}"

# 3. Substitua pelos dados do seu Supabase Session Pooler (IPv4, porta 5432)
export SB_HOST="aws-0-eu-west-1.pooler.supabase.com"
export SB_USER="postgres.<SEU-PROJECT-REF>"
export SB_PASS="<SUA-SENHA-SUPABASE>"

# 4. Primeiro deploy (mantém porta 5678 para paridade com o MCP loopback)
gcloud run deploy brightpath-n8n \
  --image=us-central1-docker.pkg.dev/${PROJECT_ID}/n8n/brightpath-n8n:latest \
  --region=us-central1 \
  --platform=managed \
  --port=5678 \
  --memory=2Gi \
  --cpu=2 \
  --cpu-boost \
  --min-instances=0 \
  --max-instances=1 \
  --timeout=300 \
  --allow-unauthenticated \
  --set-env-vars="N8N_ENCRYPTION_KEY=${N8N_KEY},N8N_RUNNERS_GRANT_TOKEN_TTL=120,NODE_OPTIONS=--max-old-space-size=1536,DB_TYPE=postgresdb,DB_POSTGRESDB_HOST=${SB_HOST},DB_POSTGRESDB_PORT=5432,DB_POSTGRESDB_DATABASE=postgres,DB_POSTGRESDB_USER=${SB_USER},DB_POSTGRESDB_PASSWORD=${SB_PASS},DB_POSTGRESDB_SCHEMA=n8n,DB_POSTGRESDB_POOL_SIZE=5,DB_POSTGRESDB_CONNECTION_TIMEOUT=60000,DB_POSTGRESDB_SSL_ENABLED=true,DB_POSTGRESDB_SSL_REJECT_UNAUTHORIZED=false"
```

> [!TIP]
> Para segurança extra em produção, você pode mover `DB_POSTGRESDB_PASSWORD` e `N8N_ENCRYPTION_KEY` para o **Secret Manager** e referenciar com `--set-secrets` (o Secret Manager oferece 6 versões ativas gratuitas).

---

## 4. Configurar `WEBHOOK_URL` com o Domínio `*.run.app`

Ao final do deploy acima, o `gcloud` imprime a URL HTTPS gerada (ex.: `https://brightpath-n8n-xxxxxx-uc.a.run.app`). Atualize as variáveis de URL no serviço:

```bash
export SERVICE_URL="https://brightpath-n8n-xxxxxx-uc.a.run.app"
export SERVICE_HOST="brightpath-n8n-xxxxxx-uc.a.run.app"

gcloud run services update brightpath-n8n \
  --region=us-central1 \
  --update-env-vars="WEBHOOK_URL=${SERVICE_URL}/,N8N_EDITOR_BASE_URL=${SERVICE_URL}/,N8N_HOST=${SERVICE_HOST}"
```

---

## 5. Keep-Alive Gratuito (Cloud Scheduler a cada 3 dias)

Como o Cloud Run escala para 0, crie um job gratuito no Cloud Scheduler para acordar o serviço periodicamente e disparar o healthcheck (e depois mantenha o workflow `04` ativo ou crie um webhook simples que rode `SELECT 1` no Supabase se quiser garantir atividade no banco):

```bash
gcloud scheduler jobs create http brightpath-n8n-keepalive \
  --location=us-central1 \
  --schedule="0 9 */3 * *" \
  --time-zone="America/Sao_Paulo" \
  --uri="${SERVICE_URL}/healthz" \
  --http-method=GET
```

> **Dica:** o endpoint `/healthz` já acorda o n8n e executa a validação da conexão Postgres com o Supabase (pois `DB_TYPE=postgresdb`), mantendo tanto o serviço quanto o projeto Supabase Free Tier ativos!

---

## 6. Conectar Slack, Google OAuth2 e Workflows

1. Acesse `${SERVICE_URL}` e crie a conta admin do n8n.
2. **Slack App (`api.slack.com/apps`):**
   - Em **Event Subscriptions → Request URL**, substitua pela nova URL:
     ```text
     https://<SERVICE_HOST>/webhook/brightpath-slack-agent-trigger/webhook
     ```
3. **Google Cloud Console → Credentials → OAuth 2.0 Client ID:**
   - Adicione em **Authorized redirect URIs**:
     ```text
     https://<SERVICE_HOST>/rest/oauth2-credential/callback
     ```
4. No n8n (`${SERVICE_URL}`), cadastre as credenciais (**Slack API**, **Google Gemini(PaLM) API**, **Postgres** do Supabase Session Pooler, **MCP Bearer Auth**, e as 3 OAuth2 do Google — Drive, Gmail e Calendar).
5. Importe os workflows `01`–`05`, conecte as credenciais, selecione o sub-workflow `03` no nó `Search Knowledge Base` do `01`, e clique em **Publish** em `01`, `03`, `04` e `05`.
   - *(Os 25 chunks já estão salvos em `public.kb_documents` no Supabase — não precisa rodar a ingestão `02` novamente.)*
6. Desligue o `ngrok` e o Docker local e teste mencionando `@BrightPath Co-Pilot` no Slack!

---

## 7. Higiene do Free Tier (Artifact Registry)

O Artifact Registry oferece **0,5 GB grátis**. Sempre que fizer um novo build no futuro, apague revisões/digests antigos da imagem `brightpath-n8n` para evitar cobrança residual de armazenamento:

```bash
gcloud artifacts docker images list \
  us-central1-docker.pkg.dev/${PROJECT_ID}/n8n/brightpath-n8n \
  --include-tags
```
