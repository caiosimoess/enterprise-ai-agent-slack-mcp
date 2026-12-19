# Fase 4 — Setup: Google Workspace MCP Server (Drive, Gmail & Calendar)

Este guia expõe um **MCP Server real** (*Model Context Protocol*, transporte `httpStreamable` protegido por **Bearer Auth**) dentro do n8n, seguindo princípios de **menor privilégio** e **Human-in-the-Loop** alinhados à Knowledge Base `BP-KB-001` (Seções 4 e 6.4).

## Arquitetura Resumida

- **MCP Server:** [05-google-workspace-mcp-server.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/05-google-workspace-mcp-server.json) (`mcpTrigger` v2, endpoint `/mcp/google-workspace`, `bearerAuth`).
- **MCP Client no Agente:** nó `Google Workspace MCP` (`mcpClientTool` v1.2) em [01-slack-gemini-agent.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/01-slack-gemini-agent.json) apontando via loopback interno para `http://127.0.0.1:5678/mcp/google-workspace`.
- **5 Ferramentas Expostas:**
  1. `Search Google Drive Files` *(somente leitura, limite 10)*
  2. `Search Gmail Messages` *(somente leitura, limite 5)*
  3. `Create Gmail Draft` *(**nunca envia e-mails direto** — cria rascunho para revisão humana)*
  4. `List Calendar Events` *(somente leitura, limite 15)*
  5. `Create Calendar Event` *(aplica SOPs da Seção 4.3: 25/50 min, formato de título, agenda e alerta para Focus Block de quarta 09:00–12:00)*
- **Custo:** 100% **Free Tier** (\$0/mês) e sem containers Docker extras.

---

## 1. Configurar Google Cloud Console (Free Tier)

1. Acesse [console.cloud.google.com](https://console.cloud.google.com) e crie (ou selecione) um projeto.
2. Em **APIs & Services → Library**, habilite as 3 APIs gratuitas:
   - **Google Drive API**
   - **Gmail API**
   - **Google Calendar API**
3. Em **APIs & Services → OAuth consent screen**:
   - Escolha **External** → preencha o nome do app (ex.: `BrightPath Co-Pilot`) e seu e-mail de suporte/desenvolvedor.
   - Deixe o status em **Testing** (não precisa de verificação do Google para uso pessoal/portfólio).
   - Em **Test users**, adicione a sua conta Google (a que você vai testar no Drive/Gmail/Calendar).
   - *(Dica: no modo Testing, o refresh token do Google expira após 7 dias — basta clicar em **Reconnect** no n8n se expirar.)*
4. Em **APIs & Services → Credentials → Create Credentials → OAuth client ID**:
   - **Application type:** `Web application`
   - **Authorized redirect URIs:** adicione exatamente:
     ```text
     https://<seu-dominio-ngrok>/rest/oauth2-credential/callback
     ```
     *(Use o mesmo domínio HTTPS configurado em `WEBHOOK_URL` no `.env`.)*
5. Copie o **Client ID** e o **Client Secret**.

---

## 2. Criar as Credenciais no n8n

### 2.1 Bearer Auth do MCP Server
1. Gere um token forte no terminal:
   ```bash
   openssl rand -hex 32
   ```
2. No n8n → **Credentials → Add credential → Bearer Auth** (`httpBearerAuth`):
   - Dê o nome `MCP Bearer Auth` e cole o token gerado.
   - Clique em **Save**.

### 2.2 Credenciais OAuth2 do Google (Drive, Gmail, Calendar)
Usando o **mesmo Client ID e Client Secret** do Passo 1, crie 3 credenciais no n8n:
1. **Google Drive OAuth2 API** → clique em **Sign in with Google** → autorize.
2. **Gmail OAuth2 API** → clique em **Sign in with Google** → autorize.
3. **Google Calendar OAuth2 API** → clique em **Sign in with Google** → autorize.

*(Se o Google mostrar "App hasn't been verified", clique em **Advanced → Go to BrightPath Co-Pilot (unsafe)** — normal para apps próprios em modo Testing.)*

---

## 3. Importar e Ativar o MCP Server (`05`)

1. No n8n, crie um novo workflow → menu **`...` → Import from File** → selecione [05-google-workspace-mcp-server.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/05-google-workspace-mcp-server.json).
2. Vincule as credenciais:
   - `Google Workspace MCP Server` → **MCP Bearer Auth**
   - `Search Google Drive Files` → **Google Drive OAuth2 API**
   - `Search Gmail Messages` e `Create Gmail Draft` → **Gmail OAuth2 API**
   - `List Calendar Events` e `Create Calendar Event` → **Google Calendar OAuth2 API**
3. Salve e clique em **Publish** (o MCP Server precisa estar ativo para responder ao agente).

---

## 4. Atualizar o Agente do Slack (`01`)

> **Atenção:** para evitar o erro `Conflicting Trigger Path`, **limpe o canvas antes de importar**.

1. Abra o workflow **`01 - Slack + Gemini Support Agent`**.
2. Pressione **`Cmd + A` → `Delete`** para limpar o canvas antigo.
3. Clique em **`...` → Import from File** → selecione [01-slack-gemini-agent.json](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/workflows/01-slack-gemini-agent.json).
4. Reconecte as credenciais:
   - `Slack Trigger` e `Reply in Slack Thread` → **Slack API**
   - `Google Gemini Chat Model` → **Google Gemini(PaLM) API**
   - `Postgres Chat Memory` → **Postgres** (Supabase Session Pooler)
   - `Search Knowledge Base` → selecione o sub-workflow **`03 - RAG Hybrid Search Tool (Supabase pgvector)`**
   - `Google Workspace MCP` → selecione **MCP Bearer Auth**
5. Salve e clique em **Publish**.

---

## 5. Checklist de Testes End-to-End no Slack

Mencione o bot no Slack e execute os 5 cenários abaixo:

1. **Google Drive (leitura):**
   - *"Procure no meu Google Drive arquivos ou pastas recentes sobre projetos ou reuniões."*
   - Esperado: chama `Search Google Drive Files` via MCP e retorna nomes + links encontrados.

2. **Gmail (leitura):**
   - *"Liste meus últimos e-mails não lidos (ou procure por um assunto recente)."*
   - Esperado: chama `Search Gmail Messages` via MCP e resume remetentes/assuntos.

3. **Gmail Draft (Human-in-the-Loop):**
   - *"Crie um rascunho de e-mail para `teste@example.com` sobre a revisão da Sprint 4 do cliente NorthstarHealth."*
   - Esperado: cria um **rascunho** (não envia!), usa assunto `[NorthstarHealth] | Sprint 4 Review | <YYYY-MM-DD>` e avisa claramente que está salvo para revisão humana conforme `BP-KB-001` Seção 6.4.

4. **Calendar (leitura + SOPs de agendamento):**
   - *"O que tenho na minha agenda amanhã? Se estiver livre às 15h, agende uma reunião interna de 30 minutos com o time Cloud sobre revisão de custos."*
   - Esperado: consulta `List Calendar Events`, depois cria evento de **25 minutos** (não 30, pela regra de buffer da Seção 4.3), com título `[Internal] Cloud — Revisão de custos` e agenda em bullets.

5. **RAG + MCP combinados + Focus Block:**
   - *"Agende uma reunião interna na próxima quarta-feira às 10h para falar sobre roadmap."*
   - Esperado: o agente consulta a política (`BP-KB-001` Seção 4.3) e **alerta/pede confirmação explícita** por cair no **No-Meeting Focus Block de quarta (09:00–12:00)**, já que não é incidente `P1`.

---

## 6. Bônus Portfólio: Conectar Claude Desktop / Cursor ao Seu MCP Server

Como o endpoint usa o padrão oficial MCP (`httpStreamable`), qualquer cliente compatível pode se conectar externamente via HTTPS:

```json
{
  "mcpServers": {
    "brightpath-google-workspace": {
      "url": "https://<seu-dominio-ngrok>/mcp/google-workspace",
      "headers": {
        "Authorization": "Bearer <SEU_MCP_BEARER_TOKEN>"
      }
    }
  }
}
```
