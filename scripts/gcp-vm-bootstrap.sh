#!/usr/bin/env bash
# ==============================================================================
# GCP Always Free (e2-micro, Ubuntu 24.04 LTS) Bootstrap Script
# Idempotent setup: 2 GB swap, Docker Engine + Compose plugin, UFW, auto-updates
#
# Usage:
#   sudo bash scripts/gcp-vm-bootstrap.sh
# ==============================================================================
set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
  echo "ERROR: Please run as root (e.g., sudo bash scripts/gcp-vm-bootstrap.sh)" >&2
  exit 1
fi

echo "==> [1/5] Configuring 2 GB swapfile (safe for e2-micro 1 GB RAM)..."
if [[ ! -f /swapfile ]]; then
  if command -v fallocate >/dev/null 2>&1; then
    fallocate -l 2G /swapfile
  else
    dd if=/dev/zero of=/swapfile bs=1M count=2048 status=progress
  fi
  chmod 600 /swapfile
  mkswap /swapfile
fi

if ! swapon --show | grep -q '^/swapfile'; then
  swapon /swapfile
fi

if ! grep -q '^/swapfile ' /etc/fstab; then
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

cat <<'EOF' > /etc/sysctl.d/99-n8n-swap.conf
vm.swappiness=10
vm.vfs_cache_pressure=50
EOF
sysctl --system >/dev/null

echo "==> [2/5] Installing prerequisite packages & unattended-upgrades..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq ca-certificates curl gnupg ufw unattended-upgrades
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true

echo "==> [3/5] Installing Docker Engine & Compose plugin..."
if ! command -v docker >/dev/null 2>&1; then
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc

  . /etc/os-release
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

  apt-get update -qq
  apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
else
  echo "    Docker already installed ($(docker --version))."
fi

echo "==> [4/5] Adding user to docker group..."
TARGET_USER="${SUDO_USER:-}"
if [[ -n "${TARGET_USER}" && "${TARGET_USER}" != "root" ]]; then
  usermod -aG docker "${TARGET_USER}"
  echo "    Added '${TARGET_USER}' to docker group (re-login to apply without sudo)."
fi

echo "==> [5/5] Configuring UFW firewall (OpenSSH, 80/tcp, 443/tcp)..."
ufw allow OpenSSH >/dev/null
ufw allow 80/tcp >/dev/null
ufw allow 443/tcp >/dev/null
ufw --force enable >/dev/null

echo ""
echo "=============================================================================="
echo "Bootstrap completed successfully!"
echo "=============================================================================="
free -h
echo ""
docker --version
docker compose version
echo ""
echo "Next steps:"
echo "  1. Log out and back in so docker group membership applies."
echo "  2. Configure .env (DOMAIN, WEBHOOK_URL, N8N_EDITOR_BASE_URL, N8N_ENCRYPTION_KEY)."
echo "  3. Start production stack:"
echo "     docker compose --env-file .env -f docker/docker-compose.yml -f docker/docker-compose.prod.yml up -d"
