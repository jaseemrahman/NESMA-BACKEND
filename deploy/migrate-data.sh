#!/usr/bin/env bash
# =============================================================================
# Copy NIT production data from the OLD server to the NEW server.
# Run on your Mac (needs root SSH to both servers). Safe to run more than once:
# a rehearsal first, then the final run at cutover - each run replaces the new
# server's database and media with a fresh copy from the old server.
#
#   bash deploy/migrate-data.sh OLD_SERVER_IP NEW_SERVER_IP
#
# What it does
#   1. old: pg_dump (custom format) + tar of /var/www/nesma/media + row counts
#   2. keeps a local copy in ~/nesma-migration/<timestamp>/   (contains personal data - delete when done)
#   3. new: stop app -> recreate nesma_db -> pg_restore -> swap media -> migrate -> clear cache -> start
#   4. carries SMTP / notification / CORS settings from the old .env into the new .env
#   5. compares row counts of every table (old vs new) and runs a health check
#
# Options: OLD_USER / NEW_USER (default root), IMPORT_ENV=0 to skip the .env import
# The old server is only read from - nothing on it is changed.
# =============================================================================
set -euo pipefail

OLD_HOST=${1:?usage: migrate-data.sh OLD_SERVER_IP NEW_SERVER_IP}
NEW_HOST=${2:?usage: migrate-data.sh OLD_SERVER_IP NEW_SERVER_IP}
OLD="${OLD_USER:-root}@$OLD_HOST"
NEW="${NEW_USER:-root}@$NEW_HOST"
IMPORT_ENV=${IMPORT_ENV:-1}
WORK="$HOME/nesma-migration/$(date +%Y%m%d-%H%M%S)"

# one SSH login per server for the whole run (password asked at most once each)
SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$HOME/.ssh/cm-nesma-%C" -o ControlPersist=15m -o ServerAliveInterval=30)
on_old() { ssh "${SSH_OPTS[@]}" "$OLD" "$@"; }
on_new() { ssh "${SSH_OPTS[@]}" "$NEW" "$@"; }
log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m!! %s\033[0m\n' "$*"; exit 1; }

# exact row count of every table
COUNT_SQL="SELECT table_name || ' ' || (xpath('/row/c/text()', query_to_xml(format('SELECT count(*) AS c FROM public.%I', table_name), false, true, '')))[1]::text
FROM information_schema.tables WHERE table_schema = 'public' AND table_type = 'BASE TABLE' ORDER BY 1;"

ENV_KEYS='^(EMAIL_[A-Z_]+|DEFAULT_FROM_EMAIL|ADMIN_NOTIFICATION_EMAIL|CORS_ALLOW_ALL_ORIGINS|CORS_ALLOWED_ORIGINS|SUBMISSION_THROTTLE_RATE|CV_MAX_SIZE_MB|PDF_EXPORT_MAX_ROWS|API_CACHE_TIMEOUT)='

install -d -m 700 "$HOME/.ssh" "$WORK"

log "Pre-flight"
on_old 'test -d /var/www/nesma/media && runuser -u postgres -- psql -Atqc "SELECT 1" nesma_db >/dev/null' \
    || die "old server: nesma_db or /var/www/nesma/media not found"
on_new 'test -f /var/www/nesma/app/.env && test -x /var/www/nesma/venv/bin/python && systemctl cat nesma >/dev/null' \
    || die "new server is not set up - run deploy/server-setup.sh there first"
echo "    both servers OK - local copy: $WORK"

log "1/4 Export from old server ($OLD_HOST)"
on_old 'runuser -u postgres -- pg_dump -Fc --no-owner --no-acl nesma_db' > "$WORK/nesma_db.dump"
on_old 'runuser -u postgres -- psql -Atq -d nesma_db' <<< "$COUNT_SQL" > "$WORK/counts_old.txt"
on_old 'tar -C /var/www/nesma -czf - media' > "$WORK/media.tar.gz"
if [ "$IMPORT_ENV" = "1" ]; then
    on_old "grep -E '$ENV_KEYS' /var/www/nesma/app/.env || true" > "$WORK/env_import"
else
    : > "$WORK/env_import"
fi
chmod 600 "$WORK"/*
[ -s "$WORK/nesma_db.dump" ] || die "database dump is empty"
echo "    database $(du -h "$WORK/nesma_db.dump" | cut -f1), media $(du -h "$WORK/media.tar.gz" | cut -f1), $(wc -l < "$WORK/counts_old.txt" | tr -d ' ') tables"

log "2/4 Upload to new server ($NEW_HOST)"
on_new 'rm -rf /root/nesma-migration && install -d -m 700 /root/nesma-migration'
scp -q "${SSH_OPTS[@]}" "$WORK/nesma_db.dump" "$WORK/media.tar.gz" "$WORK/env_import" "$NEW:/root/nesma-migration/"

log "3/4 Restore on new server"
on_new 'bash -s' <<'REMOTE'
set -euo pipefail
M=/root/nesma-migration
ROOT=/var/www/nesma
APP=$ROOT/app
DJ="runuser -u nesma -- $ROOT/venv/bin/python $APP/manage.py"
trap 'shred -u $M/env_import 2>/dev/null || true' EXIT
cd /   # runuser below must not inherit /root as working dir

runuser -u postgres -- pg_restore --list < "$M/nesma_db.dump" > /dev/null   # archive readable?

echo "    stopping app"
systemctl stop nesma

echo "    database: recreate nesma_db and restore"
runuser -u postgres -- psql -q -v ON_ERROR_STOP=1 \
    -c 'DROP DATABASE IF EXISTS nesma_db WITH (FORCE)' \
    -c 'CREATE DATABASE nesma_db OWNER nesma_user'
runuser -u postgres -- pg_restore --no-owner --no-acl --role=nesma_user --exit-on-error -d nesma_db < "$M/nesma_db.dump"

echo "    media: swap in the new copy (previous kept at $ROOT/media.previous)"
rm -rf "$ROOT/media.incoming" "$ROOT/media.previous"
install -d "$ROOT/media.incoming"
tar -C "$ROOT/media.incoming" -xzf "$M/media.tar.gz"
mv "$ROOT/media" "$ROOT/media.previous"
mv "$ROOT/media.incoming/media" "$ROOT/media"
rmdir "$ROOT/media.incoming"
chown -R nesma:www-data "$ROOT/media"
find "$ROOT/media" -type d -exec chmod 2770 {} +
find "$ROOT/media" -type f -exec chmod 660 {} +

if [ -s "$M/env_import" ]; then
    python3 "$APP/deploy/env-merge.py" "$APP/.env" < "$M/env_import"
fi

echo "    django: migrate (no-op if both servers run the same code)"
$DJ migrate --noinput

REDIS_DB=$(sed -n 's#^CACHE_URL=redis://[^/]*/\([0-9]*\).*#\1#p' "$APP/.env" | tail -1)
[ -n "$REDIS_DB" ] && redis-cli -n "$REDIS_DB" FLUSHDB > /dev/null && echo "    cache: redis db $REDIS_DB cleared"

systemctl start nesma
sleep 3
DOMAIN=$(sed -n 's#^SITE_URL=https\{0,1\}://\([^/]*\).*#\1#p' "$APP/.env" | tail -1)
if curl -fsS --max-time 10 -o /dev/null --unix-socket /run/nesma/gunicorn.sock \
        -H "Host: $DOMAIN" -H "X-Forwarded-Proto: https" http://localhost/api/career-options/; then
    echo "    health check: OK"
else
    echo "    health check: FAILED - journalctl -u nesma -n 100 --no-pager"; exit 1
fi
rm -f "$M/nesma_db.dump" "$M/media.tar.gz"
REMOTE

log "4/4 Verify row counts (old vs new)"
on_new 'runuser -u postgres -- psql -Atq -d nesma_db' <<< "$COUNT_SQL" > "$WORK/counts_new.txt"
if diff -u "$WORK/counts_old.txt" "$WORK/counts_new.txt"; then
    echo "    all $(wc -l < "$WORK/counts_new.txt" | tr -d ' ') tables match"
else
    die "row counts differ (see diff above) - was the old site written to during the copy? Run again."
fi
media_old=$(on_old 'find /var/www/nesma/media -type f | wc -l' | tr -d ' ')
media_new=$(on_new 'find /var/www/nesma/media -type f | wc -l' | tr -d ' ')
[ "$media_old" = "$media_new" ] || die "media file count differs: old $media_old, new $media_new"
echo "    media files: $media_new on both"

rm -f "$WORK/env_import"
cat <<EOF

=============================================================================
 Data migrated: $OLD_HOST  ->  $NEW_HOST
 Local copy (database + uploaded CVs - personal data):
   $WORK
 Keep it until the new server has run its first nightly backup, then delete it.
=============================================================================
EOF
