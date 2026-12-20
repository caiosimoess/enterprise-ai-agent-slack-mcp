# Fase 5B — Deploy 24/7 no GCP Always Free (`e2-micro` + Caddy HTTPS)

Este guia coloca o **BrightPath Co-Pilot** rodando 24/7 na nuvem sem depender do seu computador local, mantendo o custo mínimo possível no **Google Cloud Always Free**.

> [!WARNING]
> **Atenção sobre IPv4 externo no GCP:** a VM `e2-micro` em região elegível (`us-west1`, `us-central1` ou `us-east1`) + disco **Standard (`pd-standard`) de até 30 GB** são Always Free (\$0). Já o **IPv4 externo** costuma aparecer listado a `~$0.005/h` (~`\$3.65/mês`) dependendo do SKU/crédito da conta — por isso o Passo 1 cria um **alerta de orçamento de \$1** logo no início. Use sempre **IPv4 efêmero em uso** (nunca reserve um IP estático ocioso).

---

## 1. Criar Alerta de Orçamento de \$1 (Obrigatório)

1. No [Google Cloud Console](https://console.cloud.google.com), vá em **Billing → Budgets & alerts → Create Budget**.
2. Defina:
   - **Name:** `Free-Tier-Guard-1USD`
   - **Target amount:** `\$1.00` (mensal)
   - **Alert thresholds:** `50%`, `90%` e `100%`
3. Salve. Assim você recebe e-mail imediato se qualquer recurso começar a cobrar.

---

## 2. Criar a VM `e2-micro` Always Free

### Opção A — Via `gcloud` CLI (mais rápido)
Substitua `<SEU-PROJECT-ID>` e execute:

```bash
gcloud compute instances create brightpath-n8n \
  --project=<SEU-PROJECT-ID> \
  --zone=us-central1-a \
  --machine-type=e2-micro \
  --image-family=ubuntu-2404-lts-amd64 \
  --image-project=ubuntu-os-cloud \
  --boot-disk-size=30GB \
  --boot-disk-type=pd-standard \
  --network-tier=STANDARD \
  --tags=http-server,https-server

# Garantir regras de firewall HTTP (80) e HTTPS (443) no GCP
gcloud compute firewall-rules create allow-http-https-n8n \
  --project=<SEU-PROJECT-ID> \
  --allow=tcp:80,tcp:443 \
  --target-tags=http-server,https-server \
  --direction=INGRESS \
  --source-ranges=0.0.0.0/0
```

### Opção B — Via Console Web (checklist Always Free)
1. **Compute Engine → VM instances → Create instance**
2. **Region:** **`us-central1`**, **`us-west1`** ou **`us-east1`** *(qualquer outra região cobra!)*
3. **Machine type:** **`e2-micro`** (2 vCPU compartilhadas, 1 GB RAM)
4. **Boot disk → Change:**
   - OS: **Ubuntu 24.04 LTS**
   - Boot disk type: **Standard persistent disk (`pd-standard`)** *(NÃO use Balanced nem SSD!)*
   - Size: **30 GB**
5. **Networking:**
   - Network Service Tier: **Standard**
   - Firewall: marque **Allow HTTP traffic** e **Allow HTTPS traffic**
6. Clique em **Create** e anote o **External IP** da VM.

---

## 3. Escolher um Domínio HTTPS Gratuito

Você não precisa comprar domínio — escolha uma das opções gratuitas:

- **Opção 1 (instantânea, sem cadastro):** `sslip.io`
  - Basta usar `<IP-DA-VM>.sslip.io` (ex.: se o IP for `34.123.45.67`, seu domínio é `34.123.45.67.sslip.io`).
- **Opção 2 (nome amigável grátis):** [DuckDNS](https://www.duckdns.org)
  - Crie um subdomínio (ex.: `brightpath-copilot.duckdns.org`) e aponte para o IP externo da VM.

O **Caddy** (`docker/docker-compose.prod.yml`) gera e renova o certificado TLS **Let's Encrypt** automaticamente usando a variável `DOMAIN`.

---

## 4. Conectar via SSH e Rodar o Bootstrap

No terminal (ou botão **SSH** do Console GCP):

```bash
gcloud compute ssh brightpath-n8n --zone=us-central1-a
```

Na VM, clone o repositório e rode o script idempotente [gcp-vm-bootstrap.sh](file:///Users/caiosimoes/Documents/GitHub/enterprise-ai-agent-slack-mcp/scripts/gcp-vm-bootstrap.sh):

```bash
git clone https://github.com/<SEU-USUARIO>/enterprise-ai-agent-slack-mcp.git
cd enterprise-ai-agent-slack-mcp
sudo bash scripts/gcp-vm-bootstrap.sh
```

O script configura automaticamente:
- **2 GB de swap** (`/swapfile` persistido em `/etc/fstab` + `vm.swappiness=10`).
- **Docker Engine + Docker Compose plugin**.
- **UFW** liberando apenas `22/tcp` (SSH), `80/tcp` e `443/tcp`.
- **`unattended-upgrades`** para patches de segurança automáticos.

Saia e entre novamente no SSH para aplicar o grupo `docker` sem `sudo`:

```bash
exit
gcloud compute ssh brightpath-n8n --zone=us-central1-a
cd enterprise-ai-agent-slack-mcp
```

---

## 5. Configurar `.env` e Subir a Stack de Produção

```bash
cp .env.example .env
openssl rand -hex 32   # Copie o valor para N8N_ENCRYPTION_KEY
nano .env
```

Ajuste no `.env`:

```dotenv
DOMAIN=seu-dominio.sslip.io
WEBHOOK_URL=https://seu-dominio.sslip.io/
N8N_EDITOR_BASE_URL=https://seu-dominio.sslip.io/
N8N_PROTOCOL=https
N8N_HOST=seu-dominio.sslip.io
N8N_PROXY_HOPS=1
N8N_ENCRYPTION_KEY=<cole-o-openssl-rand-hex-32>
NODE_OPTIONS=--max-old-space-size=1024
GENERIC_TIMEZONE=America/Sao_Paulo
TZ=America/Sao_Paulo
```

> [!TIP]
> Se quiser manter exatamente as mesmas credenciais já salvas, **use uma nova chave** apenas para a VM nova (nunca comite `.env` no Git!).

Suba os containers (`n8n` + `caddy` com rotação de logs `10m x 3` e `flush_interval -1` para MCP):

```bash
docker compose -f docker/docker-compose.yml -f docker/docker-compose.prod.yml up -d
```

---

## 6. Apontar Slack, Google OAuth2 e Workflows para a VM

1. Acesse `https://<DOMAIN>` e crie a conta admin do n8n.
2. **Slack App (`api.slack.com/apps`):**
   - Em **Event Subscriptions → Request URL**, troque a URL do ngrok pela URL da VM:
     ```text
     https://<DOMAIN>/webhook/brightpath-slack-agent-trigger/webhook
     ```
3. **Google Cloud Console → Credentials → OAuth 2.0 Client ID:**
   - Adicione a nova **Authorized redirect URI**:
     ```text
     https://<DOMAIN>/rest/oauth2-credential/callback
     ```
4. No n8n (`https://<DOMAIN>`), crie as credenciais (**Slack API**, **Google Gemini(PaLM) API**, **Postgres** do Supabase Session Pooler, **MCP Bearer Auth**, e as 3 OAuth2 do Google — Drive, Gmail e Calendar).
5. Importe os workflows `01`–`05`, conecte as credenciais, selecione o sub-workflow `03` no nó `Search Knowledge Base` do `01`, e clique em **Publish** em `01`, `03`, `04` e `05`.
   - *(Os dados vetoriais em `public.kb_documents` já estão no Supabase! Você não precisa nem rodar o `02` de novo, a menos que adicione novos documentos na KB.)*
6. **Teste final 24/7:** feche o `ngrok`, desligue o Docker local no seu Mac e envie uma mensagem mencionando `@BrightPath Co-Pilot` no Slack — ele deve responder normalmente direto do GCP.

---

## 7. Verificação Operacional na VM

```bash
# Status dos containers
docker compose -f docker/docker-compose.yml -f docker/docker-compose.prod.yml ps

# Memória RAM e swap (confirme 2.0Gi em Swap)
free -h

# Disco (confirme folga nos 30 GB)
df -h /

# Healthcheck HTTPS via Caddy
curl -I https://<DOMAIN>/healthz
```
