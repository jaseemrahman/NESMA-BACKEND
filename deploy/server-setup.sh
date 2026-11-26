#!/usr/bin/env bash
# =============================================================================
# NIT (NESMA) - production server bootstrap for a fresh Ubuntu 24.04 VPS
# (Hostinger KVM 2 or similar). Run as root. Safe to re-run: every step checks
# before it changes anything, and an existing .env / database is never replaced.
#
#   curl -fsSL https://raw.githubusercontent.com/jaseemrahman/NESMA-BACKEND/main/deploy/server-setup.sh -o setup.sh
#   DOMAIN=api.example.com \
#   LE_EMAIL=ops@example.com \
#   DEPLOY_PUBKEY="ssh-ed25519 AAAA... nesma-ci" \
#   bash setup.sh
#
# Options (environment variables):
#   DOMAIN         required  public hostname of the admin + API, e.g. nit-admin.example.com
#   LE_EMAIL       optional  Let's Encrypt expiry notices (empty = register without email)
#   DEPLOY_PUBKEY  optional  public half of the GitHub Actions deploy key (forced to run deploy.sh only)
#   REPO_URL       optional  default https://github.com/jaseemrahman/NESMA-BACKEND.git
#   BRANCH         optional  default main
#   FIREWALL       optional  1 (default) = ufw allows only SSH + HTTP/HTTPS; 0 = leave the firewall alone
#   HARDEN_SSH     optional  1 (default) = key-only SSH, *only if* root already has an authorized key
#   SWAP_GB        optional  default 2 (created only when the server has no swap)
#   REDIS_DB       optional  default 7
# =============================================================================
set -euo pipefail

DOMAIN=${DOMAIN:?set DOMAIN, e.g. DOMAIN=nit-admin.example.com}
LE_EMAIL=${LE_EMAIL:-}
DEPLOY_PUBKEY=${DEPLOY_PUBKEY:-}
REPO_URL=${REPO_URL:-https://github.com/jaseemrahman/NESMA-BACKEND.git}
BRANCH=${BRANCH:-main}
FIREWALL=${FIREWALL:-1}
HARDEN_SSH=${HARDEN_SSH:-1}
SWAP_GB=${SWAP_GB:-2}
REDIS_DB=${REDIS_DB:-7}

APP_USER=nesma
ROOT_DIR=/var/www/nesma
APP=$ROOT_DIR/app
VENV=$ROOT_DIR/venv
ENV_FILE=$APP/.env
DB_NAME=nesma_db
DB_USER=nesma_user

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m!!  %s\033[0m\n' "$*"; }
as_app() { runuser -u "$APP_USER" -- "$@"; }

[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
. /etc/os-release
[ "${VERSION_ID:-}" = "24.04" ] || warn "Tested on Ubuntu 24.04 - this is ${PRETTY_NAME:-unknown}"

# --------------------------------------------------------------------------- packages
log "System packages"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get -y -q -o Dpkg::Options::=--force-confold upgrade
apt-get -y -q install \
    python3 python3-venv python3-pip git curl ca-certificates \
    postgresql redis-server nginx certbot python3-certbot-nginx \
    ufw fail2ban unattended-upgrades

# automatic security updates
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# keep journald from filling the disk
install -d /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=500M\n' > /etc/systemd/journald.conf.d/nesma.conf
systemctl restart systemd-journald

# --------------------------------------------------------------------------- swap
if [ -z "$(swapon --show --noheadings)" ]; then
    log "Creating ${SWAP_GB}G swap"
    fallocate -l "${SWAP_GB}G" /swapfile
    chmod 600 /swapfile
    mkswap /swapfile >/dev/null
    swapon /swapfile
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    sysctl -q vm.swappiness=10
    echo 'vm.swappiness=10' > /etc/sysctl.d/99-nesma-swap.conf
fi

# --------------------------------------------------------------------------- firewall / brute force
if [ "$FIREWALL" = "1" ]; then
    log "Firewall (ufw): SSH + HTTP/HTTPS only"
    ufw allow OpenSSH >/dev/null
    ufw allow 'Nginx Full' >/dev/null
    ufw --force enable >/dev/null
    ufw status | sed 's/^/    /'
fi
systemctl enable --now fail2ban >/dev/null

# --------------------------------------------------------------------------- services
log "PostgreSQL + Redis"
systemctl enable --now postgresql redis-server >/dev/null
# redis: localhost only (Ubuntu default) - make sure
grep -qE '^bind 127\.0\.0\.1' /etc/redis/redis.conf || warn "redis is not bound to 127.0.0.1 - check /etc/redis/redis.conf"

# --------------------------------------------------------------------------- app user + folders
log "App user '$APP_USER' and folders"
if ! id "$APP_USER" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "$APP_USER"
fi
usermod -aG www-data "$APP_USER"
passwd -l "$APP_USER" >/dev/null           # no password login, SSH key only
install -d -o "$APP_USER" -g www-data -m 2750 "$ROOT_DIR" "$ROOT_DIR/static"
install -d -o "$APP_USER" -g www-data -m 2770 "$ROOT_DIR/media" "$ROOT_DIR/cache"

# --------------------------------------------------------------------------- code + venv
log "Code ($REPO_URL, $BRANCH)"
if [ ! -d "$APP/.git" ]; then
    as_app git clone --quiet --branch "$BRANCH" "$REPO_URL" "$APP"
else
    as_app git -C "$APP" fetch --quiet origin "$BRANCH"
    as_app git -C "$APP" reset --quiet --hard "origin/$BRANCH"
fi
chmod 750 "$APP"
[ -x "$VENV/bin/python" ] || as_app python3 -m venv "$VENV"
as_app "$VENV/bin/pip" install --quiet --upgrade pip
as_app "$VENV/bin/pip" install --quiet -r "$APP/requirements.txt"

# --------------------------------------------------------------------------- database + .env
log "Database and .env"
if [ -f "$ENV_FILE" ]; then
    echo "    $ENV_FILE exists - kept as is"
else
    DB_PASS=$(openssl rand -hex 24)
    SECRET_KEY=$(python3 -c 'import secrets; print(secrets.token_urlsafe(50))')
    runuser -u postgres -- psql -q -v ON_ERROR_STOP=1 -v pw="$DB_PASS" <<SQL
SELECT 'CREATE ROLE $DB_USER LOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$DB_USER') \gexec
ALTER ROLE $DB_USER WITH LOGIN PASSWORD :'pw';
SELECT 'CREATE DATABASE $DB_NAME OWNER $DB_USER' WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = '$DB_NAME') \gexec
SQL
    umask 077
    cat > "$ENV_FILE" <<EOF
# NIT production settings - generated by deploy/server-setup.sh on $(date -u +%F)
# Owner $APP_USER, mode 600. Never commit. After editing: systemctl restart nesma
SECRET_KEY=$SECRET_KEY
DEBUG=False
ALLOWED_HOSTS=$DOMAIN,127.0.0.1,localhost
CSRF_TRUSTED_ORIGINS=https://$DOMAIN

DATABASE_URL=postgres://$DB_USER:$DB_PASS@127.0.0.1:5432/$DB_NAME
DB_CONN_MAX_AGE=60

CACHE_URL=redis://127.0.0.1:6379/$REDIS_DB
CACHE_KEY_PREFIX=nesma
API_CACHE_TIMEOUT=900

CORS_ALLOW_ALL_ORIGINS=True
CORS_ALLOWED_ORIGINS=https://nit-hazel.vercel.app

# SMTP - copied from the old server by deploy/migrate-data.sh, or fill in by hand
EMAIL_BACKEND=django.core.mail.backends.smtp.EmailBackend
EMAIL_HOST=smtp.gmail.com
EMAIL_PORT=587
EMAIL_USE_TLS=True
EMAIL_USE_SSL=False
EMAIL_HOST_USER=
EMAIL_HOST_PASSWORD=
# leave unset to use "NIT <EMAIL_HOST_USER>" (an empty value would break sending)
#DEFAULT_FROM_EMAIL=NIT <user@example.com>
#ADMIN_NOTIFICATION_EMAIL=admin@example.com

SUBMISSION_THROTTLE_RATE=10/hour
CV_MAX_SIZE_MB=5
PDF_EXPORT_MAX_ROWS=3000

SITE_URL=https://$DOMAIN
MEDIA_DOMAIN=https://$DOMAIN
STATIC_ROOT=$ROOT_DIR/static
MEDIA_ROOT=$ROOT_DIR/media

SECURE_SSL_REDIRECT=True
SECURE_HSTS_SECONDS=31536000
EOF
    umask 022
    chown "$APP_USER:$APP_USER" "$ENV_FILE"
    chmod 600 "$ENV_FILE"
    echo "    created $ENV_FILE (database password + SECRET_KEY generated, stored only there)"
fi

# --------------------------------------------------------------------------- django
log "Django: check, migrate, collectstatic"
as_app bash -c "cd '$APP' && '$VENV/bin/python' manage.py check --deploy --fail-level ERROR \
    && '$VENV/bin/python' manage.py migrate --noinput \
    && '$VENV/bin/python' manage.py collectstatic --noinput --verbosity 0"

# --------------------------------------------------------------------------- systemd + sudoers
log "Gunicorn service"
install -m 644 "$APP/deploy/nesma.service" /etc/systemd/system/nesma.service
systemctl daemon-reload
systemctl enable nesma >/dev/null
systemctl restart nesma

install -m 440 "$APP/deploy/sudoers-nesma" /etc/sudoers.d/nesma.tmp
if visudo -cqf /etc/sudoers.d/nesma.tmp; then
    mv /etc/sudoers.d/nesma.tmp /etc/sudoers.d/nesma
else
    rm -f /etc/sudoers.d/nesma.tmp; warn "sudoers file invalid - skipped"
fi

# --------------------------------------------------------------------------- nginx
log "Nginx site for $DOMAIN"
SITE=/etc/nginx/sites-available/nesma
if [ -f "$SITE" ] && grep -q 'managed by Certbot' "$SITE"; then
    echo "    $SITE already has SSL (certbot) - kept as is"
else
    sed "s/__DOMAIN__/$DOMAIN/g" "$APP/deploy/nginx-nesma.conf" > "$SITE"
fi
ln -sf "$SITE" /etc/nginx/sites-enabled/nesma
nginx -t -q
systemctl reload nginx

# --------------------------------------------------------------------------- SSL
log "SSL certificate"
DNS_IP=$(getent ahostsv4 "$DOMAIN" | awk 'NR==1{print $1}' || true)
if [ -n "$DNS_IP" ] && ip -4 -o addr show | grep -qw "$DNS_IP"; then
    if [ -n "$LE_EMAIL" ]; then LE_ARGS=(-m "$LE_EMAIL"); else LE_ARGS=(--register-unsafely-without-email); fi
    certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos "${LE_ARGS[@]}" --redirect --keep-until-expiring
    SSL_DONE=1
else
    warn "$DOMAIN does not point to this server yet (resolves to: ${DNS_IP:-nothing})."
    warn "After the DNS A record is live, run:  certbot --nginx -d $DOMAIN --agree-tos --redirect"
    SSL_DONE=0
fi

# --------------------------------------------------------------------------- backups
log "Daily backups (/var/backups/nesma, 14 days)"
install -m 755 "$APP/deploy/nesma-backup" /etc/cron.daily/nesma-backup
install -d -m 700 /var/backups/nesma

# --------------------------------------------------------------------------- CI deploy key
if [ -n "$DEPLOY_PUBKEY" ]; then
    log "GitHub Actions deploy key (restricted to deploy.sh)"
    case "$DEPLOY_PUBKEY" in ssh-ed25519\ *|ssh-rsa\ *|ecdsa-*) ;; *) echo "DEPLOY_PUBKEY is not a public key"; exit 1;; esac
    install -d -o "$APP_USER" -g "$APP_USER" -m 700 /home/$APP_USER/.ssh
    printf 'restrict,command="bash %s/deploy/deploy.sh" %s\n' "$APP" "$DEPLOY_PUBKEY" > /home/$APP_USER/.ssh/authorized_keys
    chown "$APP_USER:$APP_USER" /home/$APP_USER/.ssh/authorized_keys
    chmod 600 /home/$APP_USER/.ssh/authorized_keys
fi

# --------------------------------------------------------------------------- SSH hardening
if [ "$HARDEN_SSH" = "1" ]; then
    if [ -s /root/.ssh/authorized_keys ]; then
        log "SSH: key-only login"
        cat > /etc/ssh/sshd_config.d/10-nesma-hardening.conf <<'EOF'
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin prohibit-password
MaxAuthTries 4
EOF
        sshd -t && { systemctl reload ssh 2>/dev/null || systemctl restart ssh; }
    else
        warn "root has no SSH key yet - password login left ON. Add your key (ssh-copy-id root@SERVER) and re-run to disable passwords."
    fi
fi

# --------------------------------------------------------------------------- health + summary
sleep 2
if curl -fsS --max-time 10 -o /dev/null --unix-socket /run/nesma/gunicorn.sock \
        -H "Host: $DOMAIN" -H "X-Forwarded-Proto: https" http://localhost/api/career-options/; then
    HEALTH=OK
else
    HEALTH="FAILED - journalctl -u nesma -n 100 --no-pager"
fi

PUBLIC_IP=$(ip -4 -o route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}')
cat <<EOF

=============================================================================
 NIT server ready
-----------------------------------------------------------------------------
 App health (gunicorn)   : $HEALTH
 SSL                     : $([ "$SSL_DONE" = 1 ] && echo "issued for $DOMAIN" || echo "PENDING - point DNS, then run certbot (see above)")
 Domain                  : https://$DOMAIN   (admin)   https://$DOMAIN/api/   (API)

 DNS record to create    : A   $DOMAIN  ->  ${PUBLIC_IP:-<server IP>}

 GitHub secrets (Settings > Secrets and variables > Actions):
   HOST          = ${PUBLIC_IP:-<server IP>}
   USERNAME      = $APP_USER
   SSH_KEY       = the PRIVATE deploy key (pbcopy < ~/.ssh/nesma_deploy_prod)
   SSH_HOST_KEY  = $(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)
 GitHub variable:
   PRODUCTION_URL = https://$DOMAIN

 Next: copy data from the old server  ->  deploy/migrate-data.sh (run on your Mac)
=============================================================================
EOF
