#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

INSTALL_DIR="/opt/zluggish"
STORAGE_DIR="/var/lib/zluggish/storage"
CONFIG_DIR="/etc/zluggish"
SERVICE_USER="zluggish"
MODE=""
DOMAIN=""
PUBLIC_URL=""
WEB_PORT="8080"
CDN_PORT="8088"
API_PORT="8443"
TCP_PORT="3025"
UDP_PORT="3024"
ADVERTISED_IP=""
GAME_IP=""
SSL_CERT=""
SSL_KEY=""
RECONFIGURE="false"
NON_INTERACTIVE="false"
DRY_RUN="false"

WEB_PORT_SET="false"

usage() {
  cat <<'EOF'
Usage: sudo ./scripts/install-bare-metal.sh [OPTIONS]

Install Zluggish bare-metal on Debian/Ubuntu with systemd and an existing nginx
setup (/etc/nginx/sites-available and /etc/nginx/sites-enabled).

Options:
  --mode MODE             Port integration mode with nginx:
                            shared-nginx  Proxy web app, cdn.zwift.com (80), and
                                          *.zwift.com (443) via nginx sites-enabled (default)
                            dedicated-ip  Proxy web app via nginx; bind game ports
                                          (80, 443, 3024/udp, 3025/tcp) on --game-ip
                            web-only      Proxy web app via nginx; bind game API/CDN
                                          on --api-port/--cdn-port without nginx Zwift sites
  --domain DOMAIN         Server name for the web app nginx site (e.g. zluggish.example.com)
  --public-url URL        Public URL for network.web.publicUrl (e.g. https://zluggish.example.com)
  --web-port PORT         Internal HTTP port for Zluggish web app (default: 8080)
  --cdn-port PORT         Internal HTTP port for Zwift CDN in shared-nginx/web-only (default: 8088)
  --api-port PORT         Internal HTTPS port for Zwift API in shared-nginx/web-only (default: 8443)
  --tcp-port PORT         Game TCP relay port (default: 3025)
  --udp-port PORT         Game UDP relay port (default: 3024)
  --advertised-ip IP      IP address clients use to reach this server (auto-detected if omitted)
  --game-ip IP            Dedicated IP for game listeners when --mode dedicated-ip is used
  --ssl-cert PATH         TLS certificate file for the web app nginx virtual host (optional)
  --ssl-key PATH          TLS private key file for the web app nginx virtual host (optional)
  --install-dir DIR       Application install path (default: /opt/zluggish)
  --storage-dir DIR       Persistent storage path (default: /var/lib/zluggish/storage)
  --user NAME             System user for the service (default: zluggish)
  --reconfigure           Overwrite existing /etc/zluggish/zluggish.config.ts
  --non-interactive       Do not prompt; use defaults/flags
  --dry-run               Print planned actions and generated configs without applying changes
  -h, --help              Show this help message
EOF
}

log() {
  printf '[zluggish-install] %s\n' "$*"
}

die() {
  printf '[zluggish-install] ERROR: %s\n' "$*" >&2
  exit 1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="${2:-}"
      shift 2
      ;;
    --domain)
      DOMAIN="${2:-}"
      shift 2
      ;;
    --public-url)
      PUBLIC_URL="${2:-}"
      shift 2
      ;;
    --web-port)
      WEB_PORT="${2:-}"
      WEB_PORT_SET="true"
      shift 2
      ;;
    --cdn-port)
      CDN_PORT="${2:-}"
      shift 2
      ;;
    --api-port)
      API_PORT="${2:-}"
      shift 2
      ;;
    --tcp-port)
      TCP_PORT="${2:-}"
      shift 2
      ;;
    --udp-port)
      UDP_PORT="${2:-}"
      shift 2
      ;;
    --advertised-ip)
      ADVERTISED_IP="${2:-}"
      shift 2
      ;;
    --game-ip)
      GAME_IP="${2:-}"
      shift 2
      ;;
    --ssl-cert)
      SSL_CERT="${2:-}"
      shift 2
      ;;
    --ssl-key)
      SSL_KEY="${2:-}"
      shift 2
      ;;
    --install-dir)
      INSTALL_DIR="${2:-}"
      shift 2
      ;;
    --storage-dir)
      STORAGE_DIR="${2:-}"
      shift 2
      ;;
    --user)
      SERVICE_USER="${2:-}"
      shift 2
      ;;
    --reconfigure)
      RECONFIGURE="true"
      shift
      ;;
    --non-interactive)
      NON_INTERACTIVE="true"
      shift
      ;;
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "Unknown option: $1 (see --help)"
      ;;
  esac
done

validate_port() {
  local name="$1"
  local value="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || die "$name must be an integer between 1 and 65535 (got '$value')"
  (( value >= 1 && value <= 65535 )) || die "$name must be between 1 and 65535 (got '$value')"
}

validate_ip() {
  local name="$1"
  local value="$2"
  [[ -n "$value" ]] || die "$name cannot be empty"
  [[ "$value" != "0.0.0.0" && "$value" != "::" && "$value" != "0:0:0:0:0:0:0:0" ]] ||
    die "$name cannot be a wildcard address ('$value')"
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import ipaddress, sys; ipaddress.ip_address(sys.argv[1])' "$value" 2>/dev/null ||
      die "$name must be a valid IPv4 or IPv6 address (got '$value')"
  else
    [[ "$value" =~ ^[0-9a-fA-F:.]+$ ]] || die "$name does not look like an IP address (got '$value')"
  fi
}

validate_single_line() {
  local name="$1"
  local value="$2"
  [[ ! "$value" =~ [[:space:]\;\'\"\\] ]] || die "$name contains invalid characters: '$value'"
}

detect_default_ip() {
  local detected=""
  if command -v ip >/dev/null 2>&1; then
    detected="$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  fi
  if [[ -z "$detected" ]] && command -v hostname >/dev/null 2>&1; then
    detected="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  printf '%s' "${detected:-127.0.0.1}"
}

prompt_if_interactive() {
  local var_name="$1"
  local prompt_text="$2"
  local default_value="$3"
  local current_value="${!var_name}"

  if [[ -n "$current_value" ]]; then
    return
  fi

  if [[ "$NON_INTERACTIVE" == "true" || ! -t 0 ]]; then
    printf -v "$var_name" '%s' "$default_value"
    return
  fi

  local reply=""
  read -r -p "${prompt_text} [${default_value}]: " reply
  printf -v "$var_name" '%s' "${reply:-$default_value}"
}

if [[ "$DRY_RUN" != "true" ]]; then
  [[ "$(id -u)" -eq 0 ]] || die "Run this script as root (for example with sudo)."
  [[ -f /etc/debian_version ]] || die "This script targets Debian/Ubuntu systems."
  command -v apt-get >/dev/null 2>&1 || die "apt-get is required."
  command -v systemctl >/dev/null 2>&1 || die "systemd (systemctl) is required."
fi

[[ -f "${REPO_ROOT}/package.json" && -f "${REPO_ROOT}/server/package.json" ]] ||
  die "Must be run from inside a Zluggish repository checkout."

DEFAULT_IP="$(detect_default_ip)"

if [[ -z "$MODE" && "$NON_INTERACTIVE" != "true" && -t 0 ]]; then
  cat <<'EOF'
How should Zluggish share ports 80 and 443 with nginx?
  1) shared-nginx  - nginx sites-enabled proxies web app, cdn.zwift.com (80), and *.zwift.com (443)
  2) dedicated-ip  - nginx proxies web app; Zluggish binds 80/443/3024/3025 directly on a dedicated LAN IP
  3) web-only      - nginx proxies web app only; Zluggish binds non-privileged API/CDN ports
EOF
  read -r -p "Choose mode [1]: " mode_choice
  case "${mode_choice:-1}" in
    1|shared-nginx) MODE="shared-nginx" ;;
    2|dedicated-ip) MODE="dedicated-ip" ;;
    3|web-only) MODE="web-only" ;;
    *) die "Invalid mode selection: ${mode_choice}" ;;
  esac
fi
MODE="${MODE:-shared-nginx}"

case "$MODE" in
  shared-nginx|dedicated-ip|web-only) ;;
  *) die "Unsupported --mode '$MODE' (expected shared-nginx, dedicated-ip, or web-only)" ;;
esac

if [[ "$MODE" == "dedicated-ip" ]]; then
  prompt_if_interactive GAME_IP "Dedicated LAN IP for Zluggish game listeners (nginx must NOT bind this IP on 80/443)" ""
  validate_ip "--game-ip" "$GAME_IP"
  ADVERTISED_IP="${ADVERTISED_IP:-$GAME_IP}"
  CDN_PORT="80"
  API_PORT="443"
fi

prompt_if_interactive ADVERTISED_IP "Advertised LAN IP for Zwift clients" "$DEFAULT_IP"
prompt_if_interactive DOMAIN "Web app nginx server_name (hostname or _ for default/IP)" "_"

if [[ "$WEB_PORT_SET" != "true" && "$NON_INTERACTIVE" != "true" && -t 0 ]]; then
  read -r -p "Internal web app port (ZLUGGISH_WEB_PORT) [${WEB_PORT}]: " port_reply
  WEB_PORT="${port_reply:-$WEB_PORT}"
fi

if [[ -z "$PUBLIC_URL" ]]; then
  if [[ -n "$SSL_CERT" || -n "$SSL_KEY" ]]; then
    if [[ "$DOMAIN" != "_" ]]; then
      PUBLIC_URL="https://${DOMAIN}"
    fi
  elif [[ "$NON_INTERACTIVE" != "true" && -t 0 && "$DOMAIN" != "_" ]]; then
    read -r -p "Public URL for network.web.publicUrl (optional, e.g. https://${DOMAIN}; empty = auto): " PUBLIC_URL
  fi
fi

if [[ "$WEB_PORT_SET" != "true" && -r "${CONFIG_DIR}/zluggish.env" ]]; then
  existing_web_port="$(awk -F= '/^ZLUGGISH_WEB_PORT=/{print $2; exit}' "${CONFIG_DIR}/zluggish.env" || true)"
  if [[ -n "$existing_web_port" ]]; then
    WEB_PORT="$existing_web_port"
  fi
fi

if [[ -n "$SSL_CERT" || -n "$SSL_KEY" ]]; then
  [[ -n "$SSL_CERT" && -n "$SSL_KEY" ]] || die "--ssl-cert and --ssl-key must both be provided together"
  if [[ "$DRY_RUN" != "true" ]]; then
    [[ -r "$SSL_CERT" ]] || die "SSL certificate not readable: $SSL_CERT"
    [[ -r "$SSL_KEY" ]] || die "SSL private key not readable: $SSL_KEY"
  fi
fi

validate_ip "--advertised-ip" "$ADVERTISED_IP"
validate_port "--web-port" "$WEB_PORT"
validate_port "--cdn-port" "$CDN_PORT"
validate_port "--api-port" "$API_PORT"
validate_port "--tcp-port" "$TCP_PORT"
validate_port "--udp-port" "$UDP_PORT"
validate_single_line "--domain" "$DOMAIN"
if [[ -n "$PUBLIC_URL" ]]; then
  validate_single_line "--public-url" "$PUBLIC_URL"
  [[ "$PUBLIC_URL" =~ ^https?://[^/]+/?$ ]] ||
    die "--public-url must be an http:// or https:// origin without a path (got '$PUBLIC_URL')"
fi

for other_port in "$CDN_PORT" "$API_PORT" "$TCP_PORT" "$UDP_PORT"; do
  [[ "$WEB_PORT" != "$other_port" ]] ||
    die "--web-port ($WEB_PORT) conflicts with another configured Zluggish port ($other_port)"
done

TOOLS_DIR="$(dirname -- "$STORAGE_DIR")/tools"
CONFIG_FILE="${CONFIG_DIR}/zluggish.config.ts"
ENV_FILE="${CONFIG_DIR}/zluggish.env"
SERVICE_FILE="/etc/systemd/system/zluggish.service"
NGINX_AVAILABLE="/etc/nginx/sites-available"
NGINX_ENABLED="/etc/nginx/sites-enabled"

render_zluggish_config() {
  local public_url_ts="null"
  if [[ -n "$PUBLIC_URL" ]]; then
    public_url_ts="'${PUBLIC_URL%/}'"
  fi

  local cdn_host_ts="'127.0.0.1'"
  local api_host_ts="'127.0.0.2'"
  local relay_host_ts="'0.0.0.0'"
  if [[ "$MODE" == "dedicated-ip" ]]; then
    cdn_host_ts="'${GAME_IP}'"
    api_host_ts="'${GAME_IP}'"
    relay_host_ts="'${GAME_IP}'"
  fi

  cat <<EOF
import { defineConfig, envInteger } from 'zluggish/config';

export default defineConfig(({ env }) => ({
  storageDir: '${STORAGE_DIR}',
  server: {
    advertisedIp: '${ADVERTISED_IP}',
  },
  network: {
    host: '127.0.0.1',
    web: {
      enabled: true,
      host: '127.0.0.1',
      port: envInteger(env.ZLUGGISH_WEB_PORT, ${WEB_PORT}),
      publicUrl: ${public_url_ts},
    },
    cdn: { host: ${cdn_host_ts}, port: ${CDN_PORT} },
    api: { host: ${api_host_ts}, port: ${API_PORT}, useCert: true },
    tcp: { host: ${relay_host_ts}, port: ${TCP_PORT} },
    udp: { host: ${relay_host_ts}, port: ${UDP_PORT} },
  },
}));
EOF
}

render_env_file() {
  cat <<EOF
NODE_ENV=production
ZLUGGISH_CONFIG=${CONFIG_FILE}
ZLUGGISH_STORAGE_DIR=${STORAGE_DIR}
ZLUGGISH_WEB_PORT=${WEB_PORT}
EOF
}

render_systemd_unit() {
  local node_bin="$1"
  local cap_line=""
  if [[ "$MODE" == "dedicated-ip" ]]; then
    cap_line="AmbientCapabilities=CAP_NET_BIND_SERVICE"$'\n'"CapabilityBoundingSet=CAP_NET_BIND_SERVICE"
  fi

  cat <<EOF
[Unit]
Description=Zluggish Zwift Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}/server
EnvironmentFile=${ENV_FILE}
ExecStart=${node_bin} ${INSTALL_DIR}/server/dist/src/main.js --config ${CONFIG_FILE}
Restart=on-failure
RestartSec=5
TimeoutStopSec=15
${cap_line}
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=${STORAGE_DIR} ${TOOLS_DIR}

[Install]
WantedBy=multi-user.target
EOF
}

render_nginx_web() {
  if [[ -n "$SSL_CERT" && -n "$SSL_KEY" ]]; then
    cat <<EOF
server {
    listen 80;
    server_name ${DOMAIN};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    server_name ${DOMAIN};

    ssl_certificate ${SSL_CERT};
    ssl_certificate_key ${SSL_KEY};

    client_max_body_size 1024M;

    location / {
        proxy_pass http://127.0.0.1:${WEB_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_request_buffering off;
        proxy_read_timeout 7200s;
        proxy_send_timeout 7200s;
    }
}
EOF
  else
    cat <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    client_max_body_size 1024M;

    location / {
        proxy_pass http://127.0.0.1:${WEB_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_request_buffering off;
        proxy_read_timeout 7200s;
        proxy_send_timeout 7200s;
    }
}
EOF
  fi
}

render_nginx_cdn() {
  cat <<EOF
server {
    listen 80;
    server_name cdn.zwift.com;

    location / {
        proxy_pass http://127.0.0.1:${CDN_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF
}

render_nginx_api() {
  cat <<EOF
server {
    listen 443 ssl;
    server_name us-or-rly101.zwift.com secure.zwift.com launcher.zwift.com;

    ssl_certificate ${STORAGE_DIR}/tls/zwift-server.pem;
    ssl_certificate_key ${STORAGE_DIR}/tls/zwift-server.pem;

    client_max_body_size 16M;

    location / {
        proxy_pass https://127.0.0.2:${API_PORT};
        proxy_bind 127.0.0.2;
        proxy_http_version 1.1;
        proxy_set_header Host \$http_host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_ssl_server_name on;
        proxy_ssl_verify off;
    }
}
EOF
}

if [[ "$DRY_RUN" == "true" ]]; then
  log "Dry run summary:"
  log "  Mode:          ${MODE}"
  log "  Install dir:   ${INSTALL_DIR}"
  log "  Storage dir:   ${STORAGE_DIR}"
  log "  Config dir:    ${CONFIG_DIR}"
  log "  Advertised IP: ${ADVERTISED_IP}"
  log "  Web port:      ${WEB_PORT}"
  log "  Domain:        ${DOMAIN}"
  printf '\n--- %s ---\n' "$ENV_FILE"
  render_env_file
  printf '\n--- %s ---\n' "$CONFIG_FILE"
  render_zluggish_config
  printf '\n--- %s ---\n' "$SERVICE_FILE"
  render_systemd_unit "/usr/bin/node"
  printf '\n--- %s/zluggish-web.conf ---\n' "$NGINX_AVAILABLE"
  render_nginx_web
  if [[ "$MODE" == "shared-nginx" ]]; then
    printf '\n--- %s/zluggish-cdn.conf ---\n' "$NGINX_AVAILABLE"
    render_nginx_cdn
    printf '\n--- %s/zluggish-api.conf ---\n' "$NGINX_AVAILABLE"
    render_nginx_api
  fi
  exit 0
fi

log "Installing system dependencies..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq curl ca-certificates gnupg tar gzip build-essential python3 nginx

ensure_node_26() {
  local current_major=""
  local current_minor=""
  if command -v node >/dev/null 2>&1; then
    local ver
    ver="$(node -v | sed 's/^v//')"
    current_major="${ver%%.*}"
    current_minor="${ver#*.}"
    current_minor="${current_minor%%.*}"
    if [[ "$current_major" == "26" ]] && (( current_minor >= 13 )); then
      log "Using existing Node.js v${ver}"
      return
    fi
  fi

  log "Installing Node.js 26.x via NodeSource..."
  curl -fsSL https://deb.nodesource.com/setup_26.x | bash -
  apt-get install -y -qq nodejs

  local installed_ver
  installed_ver="$(node -v | sed 's/^v//')"
  local inst_major="${installed_ver%%.*}"
  local inst_minor="${installed_ver#*.}"
  inst_minor="${inst_minor%%.*}"
  if [[ "$inst_major" != "26" ]] || (( inst_minor < 13 )); then
    die "Node.js >= 26.13 < 27 is required, found v${installed_ver}"
  fi
}

ensure_pnpm() {
  local required="12.18.0"
  if command -v pnpm >/dev/null 2>&1 && [[ "$(pnpm --version)" == "$required" ]]; then
    log "Using existing pnpm ${required}"
    return
  fi

  log "Installing pnpm@${required}..."
  npm install --global "pnpm@${required}"
}

ensure_node_26
ensure_pnpm
NODE_BIN="$(command -v node)"

if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
  log "Creating system user '${SERVICE_USER}'..."
  useradd --system --user-group --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin "$SERVICE_USER"
fi

log "Deploying application files to ${INSTALL_DIR}..."
mkdir -p "$INSTALL_DIR"
rm -rf "${INSTALL_DIR}/server" "${INSTALL_DIR}/web" "${INSTALL_DIR}/i18n" \
  "${INSTALL_DIR}/assets" "${INSTALL_DIR}/examples" "${INSTALL_DIR}/media" \
  "${INSTALL_DIR}/node_modules"

tar -C "$REPO_ROOT" \
  --exclude='node_modules' \
  --exclude='*/node_modules' \
  --exclude='server/dist' \
  --exclude='web/dist' \
  --exclude='storage' \
  --exclude='tools' \
  --exclude='.git' \
  -cf - \
  package.json pnpm-lock.yaml pnpm-workspace.yaml \
  media assets examples server web i18n | tar -C "$INSTALL_DIR" -xf -

log "Installing dependencies and building..."
(
  cd "$INSTALL_DIR"
  pnpm install --frozen-lockfile
  pnpm build
  rm -rf node_modules server/node_modules web/node_modules
  pnpm install --prod --frozen-lockfile
)

chmod +x "${INSTALL_DIR}/server/dist/src/cli/bin.js"
chown -R root:root "$INSTALL_DIR"

log "Preparing storage and config directories..."
install -d -o "$SERVICE_USER" -g "$SERVICE_USER" -m 0750 "$(dirname -- "$STORAGE_DIR")" "$STORAGE_DIR" "$TOOLS_DIR"
install -d -o root -g "$SERVICE_USER" -m 0750 "$CONFIG_DIR"

if [[ ! -f "$ENV_FILE" || "$RECONFIGURE" == "true" ]]; then
  render_env_file > "$ENV_FILE"
  chmod 0640 "$ENV_FILE"
  chown root:"$SERVICE_USER" "$ENV_FILE"
elif [[ "$WEB_PORT_SET" == "true" ]]; then
  if grep -q '^ZLUGGISH_WEB_PORT=' "$ENV_FILE"; then
    sed -i "s/^ZLUGGISH_WEB_PORT=.*/ZLUGGISH_WEB_PORT=${WEB_PORT}/" "$ENV_FILE"
  else
    printf 'ZLUGGISH_WEB_PORT=%s\n' "$WEB_PORT" >> "$ENV_FILE"
  fi
fi

if [[ ! -f "$CONFIG_FILE" || "$RECONFIGURE" == "true" ]]; then
  render_zluggish_config > "$CONFIG_FILE"
  chmod 0644 "$CONFIG_FILE"
  chown root:root "$CONFIG_FILE"
else
  log "Keeping existing ${CONFIG_FILE} (pass --reconfigure to overwrite)"
fi

cat > /usr/local/bin/zluggish <<EOF
#!/usr/bin/env sh
if [ -r '${ENV_FILE}' ]; then
  set -a
  . '${ENV_FILE}'
  set +a
fi
exec '${NODE_BIN}' '${INSTALL_DIR}/server/dist/src/cli/bin.js' "\$@"
EOF
chmod 0755 /usr/local/bin/zluggish

log "Validating Zluggish configuration..."
/usr/local/bin/zluggish config validate
/usr/local/bin/zluggish config typecheck

log "Installing systemd unit ${SERVICE_FILE}..."
render_systemd_unit "$NODE_BIN" > "$SERVICE_FILE"
chmod 0644 "$SERVICE_FILE"
systemctl daemon-reload
systemctl enable zluggish.service
systemctl restart zluggish.service

log "Waiting for Zluggish web listener on 127.0.0.1:${WEB_PORT}..."
ready="false"
for _ in $(seq 1 60); do
  if curl -fsS "http://127.0.0.1:${WEB_PORT}/health" >/dev/null 2>&1; then
    if [[ "$MODE" != "shared-nginx" || -f "${STORAGE_DIR}/tls/zwift-server.pem" ]]; then
      ready="true"
      break
    fi
  fi
  sleep 1
done

if [[ "$ready" != "true" ]]; then
  journalctl -u zluggish.service -n 40 --no-pager >&2 || true
  die "Zluggish did not become ready in time. Check 'journalctl -u zluggish -f'."
fi

log "Configuring nginx sites in ${NGINX_AVAILABLE} -> ${NGINX_ENABLED}..."
[[ -d "$NGINX_AVAILABLE" && -d "$NGINX_ENABLED" ]] ||
  die "Expected ${NGINX_AVAILABLE} and ${NGINX_ENABLED} to exist."

render_nginx_web > "${NGINX_AVAILABLE}/zluggish-web.conf"
ln -sfn "${NGINX_AVAILABLE}/zluggish-web.conf" "${NGINX_ENABLED}/zluggish-web.conf"

if [[ "$MODE" == "shared-nginx" ]]; then
  render_nginx_cdn > "${NGINX_AVAILABLE}/zluggish-cdn.conf"
  ln -sfn "${NGINX_AVAILABLE}/zluggish-cdn.conf" "${NGINX_ENABLED}/zluggish-cdn.conf"

  render_nginx_api > "${NGINX_AVAILABLE}/zluggish-api.conf"
  ln -sfn "${NGINX_AVAILABLE}/zluggish-api.conf" "${NGINX_ENABLED}/zluggish-api.conf"
fi

nginx -t
systemctl enable nginx >/dev/null 2>&1 || true
systemctl reload nginx

log "Installation complete!"
printf '\n'
printf 'Summary:\n'
printf '  Service:       systemctl status zluggish\n'
printf '  Logs:          journalctl -u zluggish -f\n'
printf '  Config:        %s\n' "$CONFIG_FILE"
printf '  Environment:   %s (ZLUGGISH_WEB_PORT=%s)\n' "$ENV_FILE" "$WEB_PORT"
printf '  Storage:       %s\n' "$STORAGE_DIR"
printf '  CLI:           zluggish --help\n'
printf '  Nginx sites:   %s/zluggish-web.conf\n' "$NGINX_ENABLED"
if [[ "$MODE" == "shared-nginx" ]]; then
  printf '                 %s/zluggish-cdn.conf\n' "$NGINX_ENABLED"
  printf '                 %s/zluggish-api.conf\n' "$NGINX_ENABLED"
  printf '\nNote: If you rotate the Zwift API certificate in Manage -> Server, reload nginx:\n'
  printf '  sudo systemctl reload nginx\n'
fi
printf '\nFirewall ports for LAN Zwift clients: 80/tcp, 443/tcp, %s/tcp, %s/udp\n' "$TCP_PORT" "$UDP_PORT"
printf '\nFirst-time setup key (if not yet configured):\n'
journalctl -u zluggish.service -n 50 --no-pager | sed -n '/Zluggish first-time setup/,/============================================================/p' || true
