#!/usr/bin/env bash
#
# install.sh — deploy the DataStudio landing page on a fresh Debian 13 VPS
#
# What it does:
#   • installs nginx + certbot, clones the repo, publishes the site
#   • issues a TLS certificate and enables auto-renewal
#   • configures a UFW firewall (SSH + HTTP + HTTPS only)
#   • installs and configures fail2ban (SSH brute-force protection)
#   • enables unattended security updates
#
# Usage:
#   sudo bash install.sh
#
# Re-running is safe: it pulls the latest repo and re-applies config.

set -euo pipefail

# ─────────────────────────────────────────────────────────────
# CONFIG — edit these before running
# ─────────────────────────────────────────────────────────────
DOMAIN="datastudio-io.com"          # your domain (no http://, no slash)
EMAIL="hello@datastudio-io.com"     # email for Let's Encrypt notices
REPO="https://github.com/SkunkBG/datastudio.git"
SSH_PORT="22"                        # change if your SSH runs on a custom port
# ─────────────────────────────────────────────────────────────

WEBROOT="/var/www/${DOMAIN}"
SRCDIR="/opt/datastudio-src"
NGINX_SITE="/etc/nginx/sites-available/${DOMAIN}"

log(){ printf '\n\033[1;34m==>\033[0m %s\n' "$1"; }
err(){ printf '\n\033[1;31mERROR:\033[0m %s\n' "$1" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || err "Run as root:  sudo bash install.sh"

# 1. Packages ─────────────────────────────────────────────────
log "Installing packages (nginx, git, certbot, ufw, fail2ban)..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq \
  nginx git certbot python3-certbot-nginx curl rsync \
  ufw fail2ban unattended-upgrades

# 2. Firewall (UFW) ───────────────────────────────────────────
# Allow SSH FIRST so we never lock ourselves out, then web ports.
log "Configuring UFW firewall (SSH ${SSH_PORT}, HTTP 80, HTTPS 443)..."
ufw allow "${SSH_PORT}/tcp" comment 'SSH'
ufw allow 80/tcp  comment 'HTTP'
ufw allow 443/tcp comment 'HTTPS'
ufw default deny incoming
ufw default allow outgoing
ufw --force enable
ufw status verbose || true

# 3. fail2ban ─────────────────────────────────────────────────
log "Configuring fail2ban (SSH jail)..."
cat > /etc/fail2ban/jail.local <<EOF
[DEFAULT]
# ban for 1 hour after 5 failures within 10 minutes
bantime  = 1h
findtime = 10m
maxretry = 5
backend  = systemd
# never ban yourself (loopback)
ignoreip = 127.0.0.1/8 ::1

[sshd]
enabled = true
port    = ${SSH_PORT}
EOF
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban
sleep 1
fail2ban-client status sshd || true

# 4. Unattended security updates ──────────────────────────────
log "Enabling automatic security updates..."
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# 5. Fetch the site from GitHub ───────────────────────────────
log "Fetching site from ${REPO}"
if [ -d "${SRCDIR}/.git" ]; then
  git -C "${SRCDIR}" fetch --depth 1 origin
  git -C "${SRCDIR}" reset --hard origin/HEAD
else
  rm -rf "${SRCDIR}"
  git clone --depth 1 "${REPO}" "${SRCDIR}"
fi

[ -f "${SRCDIR}/index.html" ] || err "index.html not found in the repo. Upload it to the repository root first."

# 6. Publish to webroot ───────────────────────────────────────
log "Publishing to ${WEBROOT}"
mkdir -p "${WEBROOT}"
rsync -a --delete --exclude='.git' "${SRCDIR}/" "${WEBROOT}/"
chown -R www-data:www-data "${WEBROOT}"

# 7. nginx site (HTTP first; certbot adds HTTPS) ──────────────
log "Writing nginx config"
cat > "${NGINX_SITE}" <<EOF
server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN} www.${DOMAIN};

    root ${WEBROOT};
    index index.html;

    location / {
        try_files \$uri \$uri/ =404;
    }

    # basic hardening
    server_tokens off;
    add_header X-Content-Type-Options nosniff;
    add_header X-Frame-Options SAMEORIGIN;
    add_header Referrer-Policy strict-origin-when-cross-origin;

    # cache static assets
    location ~* \.(css|js|png|jpg|jpeg|gif|svg|ico|woff2?)$ {
        expires 7d;
        add_header Cache-Control "public";
    }
}
EOF

ln -sf "${NGINX_SITE}" "/etc/nginx/sites-enabled/${DOMAIN}"
rm -f /etc/nginx/sites-enabled/default

nginx -t
systemctl enable nginx >/dev/null 2>&1 || true
systemctl reload nginx

# 8. TLS via Let's Encrypt ────────────────────────────────────
log "Requesting TLS certificate (Let's Encrypt)"
DNS_IP="$(getent hosts "${DOMAIN}" | awk '{print $1}' | head -n1 || true)"
SRV_IP="$(curl -4 -s ifconfig.me || true)"
if [ -n "${DNS_IP}" ] && [ -n "${SRV_IP}" ] && [ "${DNS_IP}" != "${SRV_IP}" ]; then
  echo "WARNING: ${DOMAIN} resolves to ${DNS_IP}, but this server is ${SRV_IP}."
  echo "Fix the A-record before TLS can be issued. Skipping certbot for now."
else
  certbot --nginx \
    -d "${DOMAIN}" -d "www.${DOMAIN}" \
    --non-interactive --agree-tos -m "${EMAIL}" \
    --redirect || echo "certbot failed — check DNS / firewall ports 80,443, then re-run."
fi

# 9. Certificate auto-renewal ─────────────────────────────────
# certbot ships a systemd timer that renews twice a day; make sure it's on.
log "Enabling certificate auto-renewal"
systemctl enable --now certbot.timer >/dev/null 2>&1 || true
echo "Renewal timer:"
systemctl list-timers certbot.timer --no-pager 2>/dev/null | grep certbot || true
echo "Testing renewal (dry-run)..."
certbot renew --dry-run || echo "Dry-run reported an issue — check certbot output above."

# 10. Done ────────────────────────────────────────────────────
log "Done."
echo "  Site:      https://${DOMAIN}"
echo "  Webroot:   ${WEBROOT}"
echo "  Firewall:  ufw status"
echo "  Fail2ban:  fail2ban-client status sshd"
echo "  Update:    re-run this script to pull the latest from GitHub."
