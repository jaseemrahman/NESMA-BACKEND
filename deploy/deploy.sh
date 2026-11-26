#!/usr/bin/env bash
# Zero-surprise deploy, run on the server as user `nesma` (by GitHub Actions or by hand):
#   bash /var/www/nesma/app/deploy/deploy.sh
# Steps: pull main -> install deps -> checks -> migrate -> collectstatic -> restart -> health check.
# If anything fails before the restart, the running site is untouched; if the health check fails
# after the restart, the previous commit is restored automatically.
set -euo pipefail

# `git reset` below rewrites this very file - run from a private copy so bash never reads a changing script
if [ -z "${NESMA_DEPLOY_COPY:-}" ]; then
    COPY=$(mktemp /tmp/nesma-deploy.XXXXXX)
    cp "$0" "$COPY"
    NESMA_DEPLOY_COPY=1 exec bash "$COPY" "$@"
fi
trap 'rm -f "$0"' EXIT

APP=/var/www/nesma/app
VENV=/var/www/nesma/venv
BRANCH=${BRANCH:-main}
SOCKET=/run/nesma/gunicorn.sock
HEALTH_PATH=${HEALTH_PATH:-/api/career-options/}

cd "$APP"
# domain comes from SITE_URL in .env - same script works on any server
DOMAIN=${DOMAIN:-$(sed -n 's#^SITE_URL=https\{0,1\}://\([^/]*\).*#\1#p' .env | tail -1)}
DOMAIN=${DOMAIN:-localhost}

# health check straight against gunicorn (no DNS / Nginx / SSL involved), as the proxy would send it
healthy() {
    curl -fsS --max-time 10 -o /dev/null --unix-socket "$SOCKET" \
        -H "Host: $DOMAIN" -H "X-Forwarded-Proto: https" "http://localhost$HEALTH_PATH"
}

PREVIOUS=$(git rev-parse HEAD)
echo "==> Current commit: $PREVIOUS"

git fetch --quiet origin "$BRANCH"
git reset --hard "origin/$BRANCH"
NEW=$(git rev-parse HEAD)
echo "==> Deploying commit: $NEW"

rollback() {
    echo "!! Deploy failed - restoring $PREVIOUS"
    git reset --hard "$PREVIOUS"
    "$VENV/bin/pip" install --quiet -r requirements.txt
    "$VENV/bin/python" manage.py collectstatic --noinput --verbosity 0
    sudo /usr/bin/systemctl restart nesma
    exit 1
}

"$VENV/bin/pip" install --quiet --upgrade pip
"$VENV/bin/pip" install --quiet -r requirements.txt
"$VENV/bin/python" manage.py check --deploy --fail-level ERROR
"$VENV/bin/python" manage.py migrate --noinput
"$VENV/bin/python" manage.py collectstatic --noinput --verbosity 0

sudo /usr/bin/systemctl restart nesma
sleep 3
if ! sudo /usr/bin/systemctl is-active nesma >/dev/null; then rollback; fi

for attempt in 1 2 3 4 5; do
    if healthy; then
        echo "==> Deployed $NEW - health check OK"
        exit 0
    fi
    sleep 3
done
rollback
