#!/usr/bin/env bash
set -euo pipefail

AIO_REPO="${AIO_REPO:-134679su7-code/AiO}"
AIO_BRANCH="${AIO_BRANCH:-main}"
AIO_RAW_BASE="${AIO_RAW_BASE:-https://raw.githubusercontent.com/${AIO_REPO}/${AIO_BRANCH}/server/deploy}"

FORCE_CONFIG=0
CUSTOM_DIR="${AIO_DIR:-}"

usage() {
  cat <<'EOF'
AiO Self-Hosted Server Installer (Coordinator + iroh-relay)

Usage:
  curl -fsSL https://raw.githubusercontent.com/134679su7-code/AiO/main/server/deploy/install.sh | bash
  curl -fsSL https://raw.githubusercontent.com/134679su7-code/AiO/main/server/deploy/install.sh | bash -s -- [options]

Options:
  --dir <path>   Install directory (default: /opt/aio for root, ~/aio for non-root)
  -f, --force    Overwrite existing docker-compose.yml and relay/config.toml
                 (never touches ./data or existing QAD TLS certificates)
  -h, --help     Show this help message
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir)
      if [ $# -lt 2 ]; then
        echo "[AiO] Error: --dir requires a path argument." >&2
        exit 1
      fi
      CUSTOM_DIR="$2"
      shift 2
      ;;
    -f|--force)
      FORCE_CONFIG=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "[AiO] Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

log() {
  printf '[AiO] %s\n' "$*"
}

err() {
  printf '[AiO] Error: %s\n' "$*" >&2
}

if [ -n "$CUSTOM_DIR" ]; then
  AIO_DIR="$CUSTOM_DIR"
elif [ "$(id -u)" -eq 0 ] || [ -w /opt ] || [ -w /opt/aio ]; then
  AIO_DIR="/opt/aio"
else
  AIO_DIR="${HOME}/aio"
fi

if ! command -v docker >/dev/null 2>&1; then
  err "Docker is not installed. Install Docker first, e.g.:"
  echo "  curl -fsSL https://get.docker.com | sh" >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  err "Cannot communicate with the Docker daemon."
  echo "  Try running with sudo, or add your user to the docker group:" >&2
  echo "  sudo usermod -aG docker \$USER && newgrp docker" >&2
  exit 1
fi

if docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD=(docker-compose)
else
  err "Docker Compose plugin not found. Please install docker-compose-plugin."
  exit 1
fi

download_file() {
  local url="$1"
  local dest="$2"
  local tmp="${dest}.tmp.$$"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --connect-timeout 10 "$url" -o "$tmp"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$tmp" --timeout=15 "$url"
  else
    err "Neither curl nor wget is installed."
    exit 1
  fi
  mv "$tmp" "$dest"
}

http_ok() {
  local url="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 3 "$url" >/dev/null 2>&1
  elif command -v wget >/dev/null 2>&1; then
    wget -qO /dev/null --timeout=3 "$url" >/dev/null 2>&1
  else
    return 1
  fi
}

detect_public_ip() {
  local ip=""
  local ep
  for ep in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
    if command -v curl >/dev/null 2>&1; then
      ip="$(curl -4 -fsS --max-time 3 "$ep" 2>/dev/null | tr -d '[:space:]' || true)"
    elif command -v wget >/dev/null 2>&1; then
      ip="$(wget -4 -qO- --timeout=3 "$ep" 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

log "Install directory: ${AIO_DIR}"
mkdir -p "${AIO_DIR}/data" "${AIO_DIR}/relay"
AIO_DIR="$(cd "${AIO_DIR}" && pwd)"

COMPOSE_FILE="${AIO_DIR}/docker-compose.yml"
RELAY_CONF="${AIO_DIR}/relay/config.toml"
CERT_CRT="${AIO_DIR}/relay/qad.crt"
CERT_KEY="${AIO_DIR}/relay/qad.key"

if [ ! -f "$COMPOSE_FILE" ] || [ "$FORCE_CONFIG" -eq 1 ]; then
  log "Downloading docker-compose.yml..."
  download_file "${AIO_RAW_BASE}/docker-compose.yml" "$COMPOSE_FILE"
else
  log "Keeping existing ${COMPOSE_FILE} (pass --force to overwrite)"
fi

if [ ! -f "$RELAY_CONF" ] || [ "$FORCE_CONFIG" -eq 1 ]; then
  log "Downloading relay/config.toml..."
  download_file "${AIO_RAW_BASE}/relay.toml" "$RELAY_CONF"
else
  log "Keeping existing ${RELAY_CONF} (pass --force to overwrite)"
fi

PUBLIC_IP="$(detect_public_ip || true)"

if [ ! -s "$CERT_CRT" ] || [ ! -s "$CERT_KEY" ]; then
  log "Generating self-signed QAD TLS certificate (UDP 7842)..."
  SAN="IP:127.0.0.1,DNS:localhost"
  if [ -n "$PUBLIC_IP" ]; then
    SAN="${SAN},IP:${PUBLIC_IP}"
  fi
  if command -v openssl >/dev/null 2>&1; then
    if ! openssl req -x509 -newkey rsa:2048 -nodes \
      -keyout "$CERT_KEY" -out "$CERT_CRT" \
      -days 3650 -subj "/CN=aio-relay" \
      -addext "subjectAltName=${SAN}" >/dev/null 2>&1; then
      openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$CERT_KEY" -out "$CERT_CRT" \
        -days 3650 -subj "/CN=aio-relay" >/dev/null 2>&1
    fi
    chmod 600 "$CERT_KEY"
    chmod 644 "$CERT_CRT"
  else
    log "Local openssl not found; generating certificate via temporary alpine container..."
    docker run --rm --entrypoint sh -v "${AIO_DIR}/relay:/out" alpine:3 \
      -c "apk add --no-cache openssl >/dev/null && openssl req -x509 -newkey rsa:2048 -nodes -keyout /out/qad.key -out /out/qad.crt -days 3650 -subj '/CN=aio-relay' -addext 'subjectAltName=${SAN}' && chmod 600 /out/qad.key && chmod 644 /out/qad.crt"
  fi
else
  log "Keeping existing QAD TLS certificate in ${AIO_DIR}/relay/"
fi

log "Pulling images and starting containers..."
cd "$AIO_DIR"
"${COMPOSE_CMD[@]}" pull
"${COMPOSE_CMD[@]}" up -d

COORD_OK=0
RELAY_OK=0
for _ in 1 2 3 4 5 6 7 8; do
  if [ "$COORD_OK" -eq 0 ] && http_ok "http://127.0.0.1:18443/health"; then
    COORD_OK=1
  fi
  if [ "$RELAY_OK" -eq 0 ] && http_ok "http://127.0.0.1:18444/ping"; then
    RELAY_OK=1
  fi
  if [ "$COORD_OK" -eq 1 ] && [ "$RELAY_OK" -eq 1 ]; then
    break
  fi
  sleep 1
done

echo ""
echo "============================================================"
echo "  AiO Server Deployment Summary"
echo "============================================================"
echo "  Directory  : ${AIO_DIR}"
if [ "$COORD_OK" -eq 1 ]; then
  echo "  Coordinator: OK  (http://127.0.0.1:18443/health)"
else
  echo "  Coordinator: NOT READY (check: cd ${AIO_DIR} && ${COMPOSE_CMD[*]} logs aio-coordinator)"
fi
if [ "$RELAY_OK" -eq 1 ]; then
  echo "  Relay      : OK  (http://127.0.0.1:18444/ping)"
else
  echo "  Relay      : NOT READY (check: cd ${AIO_DIR} && ${COMPOSE_CMD[*]} logs aio-relay)"
fi
echo ""
echo "  Open these ports in your VPS firewall / security group:"
echo "    - 18443/tcp  (Coordinator API & Update Proxy)"
echo "    - 18444/tcp  (iroh-relay Encrypted Relay)"
echo "    - 7842/udp   (QUIC Address Discovery / P2P NAT Traversal)"
echo ""
if [ -n "$PUBLIC_IP" ]; then
  echo "  In AiO App -> Settings -> Connect Server, enter:"
  echo "    http://${PUBLIC_IP}:18443"
else
  echo "  In AiO App -> Settings -> Connect Server, enter:"
  echo "    http://<YOUR_SERVER_IP>:18443"
fi
echo "  (Leave Relay URL and Family Key blank on the first device;"
echo "   scan the QR code on additional devices to pair.)"
echo ""
echo "  Upgrade later:"
echo "    cd ${AIO_DIR} && ${COMPOSE_CMD[*]} pull && ${COMPOSE_CMD[*]} up -d"
echo "============================================================"
