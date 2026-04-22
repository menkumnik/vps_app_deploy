#!/usr/bin/env bash
# Deploy any app repo into a standardized Dockerized setup on a VPS.
# Usage: deploy_app.sh <repo_url_or_local_path> <app_name> [domain] [port]

set -euo pipefail

# ── Args ──────────────────────────────────────────────────────────────────────
REPO="${1:-}"
APP_NAME="${2:-}"
DOMAIN="${3:-}"
PORT="${4:-}"

if [[ -z "$REPO" || -z "$APP_NAME" ]]; then
  echo "Usage: deploy_app.sh <repo> <app_name> [domain] [port]" >&2
  exit 1
fi

# Validate app name to prevent path traversal
if [[ ! "$APP_NAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
  echo "Error: app_name must be alphanumeric, dashes, or underscores only." >&2
  exit 1
fi

# ── Prerequisites ─────────────────────────────────────────────────────────────
for cmd in docker git; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "Error: '$cmd' is required but not installed." >&2
    exit 1
  fi
done

# ── Setup ─────────────────────────────────────────────────────────────────────
APP_DIR="/opt/apps/${APP_NAME}"
mkdir -p "$APP_DIR"
cd "$APP_DIR"

echo "Deploying ${APP_NAME}..."

# Clone or update repo
if [[ "$REPO" == http* || "$REPO" == git@* ]]; then
  if [[ -d .git ]]; then
    echo "Repo exists — pulling latest..."
    git pull
  else
    git clone "$REPO" .
  fi
else
  # Local path: cp -a preserves dotfiles (.env, .gitignore, etc.)
  cp -a "${REPO%/}/." .
fi

# Shared network
if ! docker network ls --format '{{.Name}}' | grep -qx "app-network"; then
  docker network create app-network
fi

# ── Compose file ──────────────────────────────────────────────────────────────
if [[ -f docker-compose.yml ]]; then
  echo "Using existing docker-compose.yml"
elif [[ -f Dockerfile ]]; then
  echo "Dockerfile found — generating docker-compose.yml"
  cat > docker-compose.yml <<EOF
services:
  ${APP_NAME}:
    build: .
    container_name: ${APP_NAME}
    restart: unless-stopped
    volumes:
      - ./data:/app/data
    env_file:
      - .env
    networks:
      - app-network

networks:
  app-network:
    external: true
EOF
else
  echo "No Dockerfile found — scaffolding default Python container"
  cat > Dockerfile <<'PYEOF'
FROM python:3.11-slim
WORKDIR /app
COPY . .
RUN pip install --no-cache-dir -r requirements.txt
CMD ["python", "main.py"]
PYEOF

  cat > docker-compose.yml <<EOF
services:
  ${APP_NAME}:
    build: .
    container_name: ${APP_NAME}
    restart: unless-stopped
    volumes:
      - ./data:/app/data
    env_file:
      - .env
    networks:
      - app-network

networks:
  app-network:
    external: true
EOF
fi

# ── Bootstrap ─────────────────────────────────────────────────────────────────
mkdir -p data

if [[ ! -f .env ]]; then
  touch .env
  echo "Warning: Created empty .env — populate secrets before use: nano ${APP_DIR}/.env"
fi

# ── Build & run ───────────────────────────────────────────────────────────────
echo "Building and starting container..."
docker compose up -d --build

# ── Caddy (optional) ──────────────────────────────────────────────────────────
if [[ -n "$DOMAIN" && -n "$PORT" ]]; then
  CADDY_FILE="/opt/caddy/Caddyfile"

  if [[ ! -f "$CADDY_FILE" ]]; then
    echo "Warning: Caddyfile not found at ${CADDY_FILE} — skipping Caddy config." >&2
  elif grep -qF "$DOMAIN" "$CADDY_FILE"; then
    echo "Caddy: entry for ${DOMAIN} already exists, skipping."
  else
    echo "Configuring Caddy for ${DOMAIN}..."
    cat >> "$CADDY_FILE" <<EOF

${DOMAIN} {
    reverse_proxy ${APP_NAME}:${PORT}
}
EOF
    if docker inspect caddy &>/dev/null; then
      docker exec caddy caddy reload --config /etc/caddy/Caddyfile
    else
      echo "Warning: 'caddy' container not running — reload skipped." >&2
    fi
  fi
fi

echo "Done. ${APP_NAME} is running."
