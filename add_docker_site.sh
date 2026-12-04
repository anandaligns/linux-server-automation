#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

require_root

DOMAIN=""
PORT=""
EMAIL=""
INCLUDE_WWW="no"
ENABLE_SSL="no"
ROBOTS_NOINDEX="no"

usage() {
    cat <<'EOF'
Usage:
  sudo bash add_docker_site.sh --domain example.com --port 8081 [--www] [--noindex] [--ssl --email admin@example.com]

--noindex serves robots.txt with "Disallow: /" and sends X-Robots-Tag on every
response. Use it for test and staging hostnames.

The site's Docker Nginx container must publish only to loopback:
  127.0.0.1:8081:80
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --domain) DOMAIN="${2:-}"; shift 2 ;;
        --port) PORT="${2:-}"; shift 2 ;;
        --email) EMAIL="${2:-}"; shift 2 ;;
        --www) INCLUDE_WWW="yes"; shift ;;
        --ssl) ENABLE_SSL="yes"; shift ;;
        --noindex) ROBOTS_NOINDEX="yes"; shift ;;
        --help|-h) usage; exit 0 ;;
        *) error "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

if [[ -z "$DOMAIN" ]]; then
    read -r -p "Domain name (example.com): " DOMAIN
fi
if [[ -z "$PORT" ]]; then
    read -r -p "Unique loopback port (for example 8081): " PORT
fi

DOMAIN="${DOMAIN,,}"
if [[ ! "$DOMAIN" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$ ]]; then
    error "Invalid domain: $DOMAIN"
    exit 1
fi
if [[ ! "$PORT" =~ ^[0-9]+$ ]] || (( PORT < 1024 || PORT > 65535 )); then
    error "Port must be a number from 1024 through 65535."
    exit 1
fi

if [[ "$ENABLE_SSL" == "yes" && -z "$EMAIL" ]]; then
    read -r -p "Email for Let's Encrypt: " EMAIL
fi
if [[ "$ENABLE_SSL" == "yes" && ! "$EMAIL" =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]]; then
    error "A valid email is required for SSL."
    exit 1
fi

SERVER_NAMES="$DOMAIN"
CERTBOT_DOMAINS=(-d "$DOMAIN")
if [[ "$INCLUDE_WWW" == "yes" ]]; then
    SERVER_NAMES="$DOMAIN www.$DOMAIN"
    CERTBOT_DOMAINS+=(-d "www.$DOMAIN")
fi

SITE_CONFIG="/etc/nginx/sites-available/$DOMAIN.conf"
SITE_LINK="/etc/nginx/sites-enabled/$DOMAIN.conf"
SITE_LOG_DIR="/var/log/nginx/docker-sites/$DOMAIN"
SITE_METADATA="/etc/nginx/docker-sites/$DOMAIN.env"

if ss -ltnH | awk '{print $4}' | grep -Eq "^(0\.0\.0\.0|\[::\]):$PORT$"; then
    error "Port $PORT is exposed on every network interface."
    error "Change Docker Compose to 127.0.0.1:$PORT:80 before continuing."
    exit 1
fi

if ! ss -ltnH | awk '{print $4}' | grep -Eq "^(127\.0\.0\.1|\[::1\]):$PORT$"; then
    warning "Nothing is currently listening on 127.0.0.1:$PORT."
    warning "The Nginx configuration can be created, but SSL and live traffic require healthy containers first."
fi

if [[ -e "$SITE_CONFIG" ]]; then
    backup_file "$SITE_CONFIG"
fi
install -d -m 0755 "$SITE_LOG_DIR"

ROBOTS_BLOCK=""
if [[ "$ROBOTS_NOINDEX" == "yes" ]]; then
    # add_header is not inherited by a location that declares its own, so the
    # header is repeated inside the robots.txt location.
    ROBOTS_BLOCK=$(cat <<'ROBOTS'

    # Test or staging site: keep it out of search engines.
    add_header X-Robots-Tag "noindex, nofollow, noarchive, nosnippet" always;

    location = /robots.txt {
        add_header X-Robots-Tag "noindex, nofollow, noarchive, nosnippet" always;
        default_type text/plain;
        return 200 "User-agent: *\nDisallow: /\n";
    }
ROBOTS
)
fi


cat > "$SITE_CONFIG" <<EOF
# Managed by add_docker_site.sh
server {
    listen 80;
    listen [::]:80;
    server_name $SERVER_NAMES;

    access_log $SITE_LOG_DIR/access.log;
    error_log $SITE_LOG_DIR/error.log warn;
    client_max_body_size 50m;

    location / {
        proxy_pass http://127.0.0.1:$PORT;
        include /etc/nginx/snippets/docker-proxy.conf;
    }
$ROBOTS_BLOCK}
EOF

ln -sfn "$SITE_CONFIG" "$SITE_LINK"

if ! nginx -t; then
    rm -f "$SITE_LINK"
    error "Nginx rejected the new site configuration. It was disabled."
    exit 1
fi
systemctl reload nginx

cat > "$SITE_METADATA" <<EOF
DOMAIN=$DOMAIN
PORT=$PORT
INCLUDE_WWW=$INCLUDE_WWW
ROBOTS_NOINDEX=$ROBOTS_NOINDEX
EOF
chmod 0644 "$SITE_METADATA"

success "HTTP reverse proxy created: $DOMAIN -> 127.0.0.1:$PORT"

if [[ "$ENABLE_SSL" == "yes" ]]; then
    if ! command -v certbot >/dev/null 2>&1; then
        error "Certbot is not installed. Run setup_nginx.sh first."
        exit 1
    fi
    info "Requesting the TLS certificate. DNS must already point to this server."
    certbot --nginx \
        --non-interactive \
        --agree-tos \
        --redirect \
        --email "$EMAIL" \
        "${CERTBOT_DOMAINS[@]}"
    success "HTTPS enabled for $SERVER_NAMES"

    # Certbot writes a plain "listen 443 ssl" block, so sites stay on HTTP/1.1
    # and lose multiplexing. Enable HTTP/2 using whichever syntax this Nginx
    # supports: the standalone directive from 1.25.1, the listen parameter
    # before that.
    nginx_version="$(nginx -v 2>&1 | sed -E 's#.*/([0-9]+\.[0-9]+).*#\1#')"
    nginx_major="${nginx_version%%.*}"
    nginx_minor="${nginx_version##*.}"

    if (( nginx_major > 1 || (nginx_major == 1 && nginx_minor >= 25) )); then
        # awk, not sed: a sed insert against these lines splits the directive
        # mid-statement because Certbot appends ipv6only and a trailing comment.
        if ! grep -qE '^[[:space:]]*http2[[:space:]]+on;' "$SITE_CONFIG"; then
            http2_temp="$(mktemp)"
            awk '!inserted && /listen[[:space:]]+.*443 ssl/ {
                     print; print "    http2 on;"; inserted = 1; next
                 } { print }' "$SITE_CONFIG" > "$http2_temp"
            install -m 0644 "$http2_temp" "$SITE_CONFIG"
            rm -f "$http2_temp"
        fi
    else
        sed -i '/listen[[:space:]].*443 ssl/ { /http2/! s/ssl/ssl http2/ }' "$SITE_CONFIG"
    fi

    if nginx -t 2>/dev/null; then
        systemctl reload nginx
        success "HTTP/2 enabled for $SERVER_NAMES (nginx $nginx_version)"
    else
        warning "Enabling HTTP/2 produced an invalid configuration; reverting."
        sed -i 's/ssl http2/ssl/; /^[[:space:]]*http2[[:space:]]\+on;$/d' "$SITE_CONFIG"
        nginx -t && systemctl reload nginx
    fi
fi

echo
echo "Test locally on the server: curl -I http://127.0.0.1:$PORT"
echo "Test through Nginx:          curl -I http://$DOMAIN"
