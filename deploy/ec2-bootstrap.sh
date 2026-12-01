#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# EASEContent AWS EC2 Bootstrap & Deployment Script
# Tested for Ubuntu 22.04/24.04 LTS and Amazon Linux 2023
# ==============================================================================
# Usage on a fresh EC2 instance:
#   curl -fsSL https://raw.githubusercontent.com/Sohamjambekar7/Content-Management-System/main/deploy/ec2-bootstrap.sh | sudo bash
# Or locally after cloning:
#   sudo bash deploy/ec2-bootstrap.sh
# ==============================================================================

REPO_URL="${REPO_URL:-https://github.com/Sohamjambekar7/Content-Management-System.git}"
INSTALL_DIR="${INSTALL_DIR:-/opt/easecontent}"
GHCR_OWNER="${GHCR_OWNER:-sohamjambekar7}"
IMAGE_TAG="${IMAGE_TAG:-latest}"
USE_PREBUILT_IMAGES="${USE_PREBUILT_IMAGES:-true}"

echo "==> [1/6] Installing Docker and Compose plugin if missing..."
if ! command -v docker >/dev/null 2>&1; then
  if [ -f /etc/os-release ] && grep -qiE "ubuntu|debian" /etc/os-release; then
    apt-get update -y
    apt-get install -y ca-certificates curl gnupg git openssl
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    chmod a+r /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  elif [ -f /etc/os-release ] && grep -qiE "amzn|amazon" /etc/os-release; then
    dnf update -y
    dnf install -y docker git openssl curl
    systemctl enable --now docker
    mkdir -p /usr/local/lib/docker/cli-plugins
    curl -SL "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m)" -o /usr/local/lib/docker/cli-plugins/docker-compose
    chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
  else
    curl -fsSL https://get.docker.com | sh
  fi
fi

systemctl enable --now docker || true
if [ -n "${SUDO_USER:-}" ]; then
  usermod -aG docker "$SUDO_USER" || true
fi

echo "==> [2/6] Configuring swap safeguard for small EC2 instances..."
if [ ! -f /swapfile ] && [ "$(free -m | awk '/^Mem:/{print $2}')" -lt 3500 ]; then
  AVAIL_MB="$(df -m / | awk 'NR==2{print $4}')"
  SWAP_MB=2048
  if [ "${AVAIL_MB}" -lt 8000 ]; then
    SWAP_MB=1024
  fi
  fallocate -l "${SWAP_MB}M" /swapfile || dd if=/dev/zero of=/swapfile bs=1M count="${SWAP_MB}"
  chmod 600 /swapfile
  mkswap /swapfile
  swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "==> [3/6] Syncing EASEContent repository in ${INSTALL_DIR}..."
if [ ! -d "${INSTALL_DIR}/.git" ]; then
  mkdir -p "$(dirname "$INSTALL_DIR")"
  git clone "$REPO_URL" "$INSTALL_DIR"
else
  git -C "$INSTALL_DIR" fetch origin
  git -C "$INSTALL_DIR" pull --ff-only origin main
fi
cd "$INSTALL_DIR"

echo "==> [4/6] Preparing production .env configuration..."
EC2_PUBLIC_IP="$(curl -fsS --max-time 3 http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || curl -fsS --max-time 4 https://checkip.amazonaws.com 2>/dev/null || echo '127.0.0.1')"
PUBLIC_ORIGIN="http://${EC2_PUBLIC_IP}"

if [ ! -f .env ]; then
  cp .env.example .env
  RAND_JWT="$(openssl rand -hex 24)"
  RAND_ENC="$(openssl rand -hex 24)"
  RAND_DB="$(openssl rand -hex 12)"
  RAND_ROOT="$(openssl rand -hex 12)"

  sed -i "s|^NODE_ENV=.*|NODE_ENV=production|" .env
  sed -i "s|^WEB_HOST_PORT=.*|WEB_HOST_PORT=80|" .env
  sed -i "s|^FRONTEND_URL=.*|FRONTEND_URL=${PUBLIC_ORIGIN}|" .env
  sed -i "s|^BACKEND_URL=.*|BACKEND_URL=${PUBLIC_ORIGIN}|" .env
  sed -i "s|^DB_AUTO_SYNC=.*|DB_AUTO_SYNC=true|" .env
  sed -i "s|^DB_PASSWORD=.*|DB_PASSWORD=${RAND_DB}|" .env
  sed -i "s|^MYSQL_ROOT_PASSWORD=.*|MYSQL_ROOT_PASSWORD=${RAND_ROOT}|" .env
  sed -i "s|^JWT_SECRET=.*|JWT_SECRET=${RAND_JWT}|" .env
  sed -i "s|^TOKEN_ENCRYPTION_KEY=.*|TOKEN_ENCRYPTION_KEY=${RAND_ENC}|" .env
  sed -i "s|^GOOGLE_REDIRECT_URI=.*|GOOGLE_REDIRECT_URI=${PUBLIC_ORIGIN}/api/youtube/callback|" .env

  {
    echo ""
    echo "# --- EC2 Deployment Settings ---"
    echo "GHCR_OWNER=${GHCR_OWNER}"
    echo "IMAGE_TAG=${IMAGE_TAG}"
    echo "REQUIRE_EMAIL_DELIVERY=false"
  } >> .env

  echo "Created .env configured for ${PUBLIC_ORIGIN}."
  echo "IMPORTANT: Add your GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET in ${INSTALL_DIR}/.env for YouTube publishing."
fi

echo "==> [5/6] Starting EASEContent containers..."
if [ "${USE_PREBUILT_IMAGES}" = "true" ] && docker compose -f docker-compose.yml -f docker-compose.prod.yml pull; then
  docker compose -f docker-compose.yml -f docker-compose.prod.yml up -d --remove-orphans
else
  echo "Prebuilt GHCR images not accessible publicly or build requested; building locally on EC2..."
  docker compose up -d --build --remove-orphans
fi

echo "==> [6/6] Waiting for /health and /ready checks..."
for i in $(seq 1 24); do
  if curl -fsS "http://127.0.0.1/health" >/dev/null 2>&1 && curl -fsS "http://127.0.0.1/ready" >/dev/null 2>&1; then
    echo ""
    echo "SUCCESS! EASEContent is live on EC2:"
    echo "  Web App : ${PUBLIC_ORIGIN}"
    echo "  Editor  : ${PUBLIC_ORIGIN}/#/editor"
    echo "  Health  : ${PUBLIC_ORIGIN}/health"
    echo "  Ready   : ${PUBLIC_ORIGIN}/ready"
    docker compose ps
    exit 0
  fi
  sleep 5
done

echo "WARNING: Services started, but readiness check did not pass within 120s. Inspect logs with: docker compose logs -f"
docker compose ps
exit 1
