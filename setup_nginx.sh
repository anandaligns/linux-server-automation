#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "$SCRIPT_DIR/common.sh"

require_root
require_ubuntu

step "Installing the shared host Nginx gateway"
export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y nginx snapd

install -d -m 0755 /etc/nginx/snippets /etc/nginx/docker-sites /var/log/nginx/docker-sites

cat > /etc/nginx/conf.d/00-connection-upgrade.conf <<'EOF'
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
EOF

cat > /etc/nginx/snippets/docker-proxy.conf <<'EOF'
proxy_http_version 1.1;
proxy_set_header Host $host;
proxy_set_header X-Real-IP $remote_addr;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
proxy_set_header X-Forwarded-Host $host;
proxy_set_header X-Forwarded-Port $server_port;
proxy_set_header X-Forwarded-Proto $scheme;
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection $connection_upgrade;
proxy_connect_timeout 15s;
proxy_send_timeout 120s;
proxy_read_timeout 120s;
proxy_buffering off;
EOF

rm -f /etc/nginx/sites-enabled/default
# Without a 443 default_server, a TLS request carrying an unknown or absent SNI
# falls through to the first HTTPS block Nginx parsed, which answers with that
# site's certificate. On a host serving several clients that leaks one client's
# domain on another's address. ssl_reject_handshake (Nginx >= 1.19.4) refuses the
# handshake outright and needs no certificate of its own.
cat > /etc/nginx/sites-available/000-default-catchall.conf <<'EOF'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 444;
}

server {
    listen 443 ssl default_server;
    listen [::]:443 ssl default_server;
    server_name _;
    ssl_reject_handshake on;
}
EOF
ln -sfn /etc/nginx/sites-available/000-default-catchall.conf /etc/nginx/sites-enabled/000-default-catchall.conf

step "Rotating the per-site access and error logs"
# Ubuntu's own /etc/logrotate.d/nginx matches /var/log/nginx/*.log only, which is
# a single level. add_docker_site.sh writes to /var/log/nginx/docker-sites/DOMAIN/,
# so without this rule every site's logs grow until the disk is full.
install -m 0644 "$SCRIPT_DIR/templates/logrotate-nginx-docker-sites" \
    /etc/logrotate.d/nginx-docker-sites
logrotate --debug /etc/logrotate.d/nginx-docker-sites >/dev/null

nginx -t
systemctl enable --now nginx
systemctl reload nginx

step "Installing Certbot"
systemctl enable --now snapd.socket
snap wait system seed.loaded

if snap list core >/dev/null 2>&1; then
    snap refresh core || true
else
    snap install core
fi

if ! snap list certbot >/dev/null 2>&1; then
    snap install --classic certbot
fi
ln -sfn /snap/bin/certbot /usr/local/bin/certbot

success "Host Nginx and Certbot are ready."
info "Do not publish any website container directly on host ports 80 or 443."
