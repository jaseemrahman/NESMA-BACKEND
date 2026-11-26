# NIT Admin & API - Hosting Guide

Nesma Infrastructure & Technology · Production server runbook · Updated 26 Nov 2026 · No passwords in this document

> New server from scratch: `deploy/server-setup.sh`. Moving servers: `deploy/MIGRATION.md`.

## 1. Overview

| Item | Value |
|------|-------|
| Admin panel | `https://admin.nesmainfrastructure.com/` |
| Website API | `https://admin.nesmainfrastructure.com/api/` |
| Old address (temporary) | `https://nit-admin.zakhf.com/` - still works, same server and data (see section 4) |
| Frontend (Next.js, Vercel) | `https://nit-hazel.vercel.app` |
| Server | Hostinger VPS KVM 2 · IP `2.24.157.248` · data centre Düsseldorf, Germany · hostname `srv2192436` |
| Server size | 2 vCPU · 8 GB RAM · 96 GB disk · 2 GB swap · dedicated to NIT |
| Operating system | Ubuntu 24.04 LTS |
| Stack | Django 4.2 · Python 3.12 · PostgreSQL 16 · Redis · Gunicorn · Nginx · Let's Encrypt |
| Repository | `https://github.com/jaseemrahman/NESMA-BACKEND` (branch `main`) |
| Deploys | Automatic on every push to `main` (GitHub Actions), after the tests pass |
| Go-live | 26 Nov 2026 (moved from the previous server `88.222.214.123`; all data verified table by table) |

Security: firewall (ufw) with only ports 22, 80 and 443 open · fail2ban · SSH with keys only (passwords disabled) ·
automatic Ubuntu security updates · HTTPS only with HSTS · database and cache reachable from the server itself only.

Speed: the server answers in about 0.02 s. What a visitor feels is mostly network distance to Germany
(about 0.1 s from the Gulf region, about 0.2 s from India).

## 2. Where the data lives

| Data | Location on the server | Size (Nov 2026) |
|------|------------------------|-----------------|
| Database | PostgreSQL 16, database `nesma_db`, user `nesma_user`, `127.0.0.1:5432` (not reachable from the internet) | ~9 MB |
| Database files | `/var/lib/postgresql/16/main` (managed by PostgreSQL - never edit by hand) | |
| Uploaded files | `/var/www/nesma/media/` - `blogs/` (public images) and `careers/` (CVs, admin login only) | ~8 MB |
| Cache | Redis database `7`, key prefix `nesma:` (safe to clear any time) | small |
| Backups | `/var/backups/nesma/` - daily database + uploads, kept 14 days | ~7 MB per day |
| Settings + secrets | `/var/www/nesma/app/.env` (owner `nesma`, mode 600) | |

The database connection string (with password) is `DATABASE_URL` in `.env`. It is not repeated in any document.

## 3. Server access

| Purpose | Command / location |
|---------|--------------------|
| Administration | `ssh root@2.24.157.248` (SSH key only). Fallback: Hostinger panel → VPS → Browser terminal |
| Add a person's SSH key | append their public key to `/root/.ssh/authorized_keys` |
| Run a command as the app user | `sudo -u nesma <command>` (from root) |
| CI deploy key | private key `~/.ssh/nesma_deploy_prod` on the maintainer's Mac (GitHub secret `SSH_KEY`) |

The `nesma` user's SSH key is restricted: it can only run the deploy script (no shell, no port forwarding).
To revoke CI access, delete its line in `/home/nesma/.ssh/authorized_keys`.

## 4. Domains, DNS & SSL

| Domain | DNS | Served by | SSL certificate |
|--------|-----|-----------|-----------------|
| `admin.nesmainfrastructure.com` (main) | A → `2.24.157.248` (also covered by the wildcard `*.nesmainfrastructure.com`) | this server, Nginx site `nesma-admin.nesmainfrastructure.com` | Let's Encrypt, auto-renew |
| `nit-admin.zakhf.com` (old) | A → `88.222.214.123` (previous server) | the previous server only forwards requests to this server | Let's Encrypt on both servers |
| `nesmainfrastructure.com` (bare) | A → two GoDaddy addresses + `2.24.157.248` | not used by the backend | - |

- DNS is managed at GoDaddy (nameservers `ns65/ns66.domaincontrol.com`).
- Unknown hostnames (e.g. random subdomains from the wildcard) are refused by Nginx.
- The bare domain is meant for the main website: remove `2.24.157.248` from it when the website moves there.
- Image links in the API still use `https://nit-admin.zakhf.com` (`MEDIA_DOMAIN`), because the website only accepts images
  from that host. After the frontend allows `admin.nesmainfrastructure.com` (Next.js `images.remotePatterns`) and uses
  `https://admin.nesmainfrastructure.com/api/`: set `MEDIA_DOMAIN=https://admin.nesmainfrastructure.com` in `.env`,
  `systemctl restart nesma`. After that the old domain can be retired.

| Task | Command (as root) |
|------|-------------------|
| Test config (always before reload) | `nginx -t` |
| Reload | `systemctl reload nginx` |
| Access / error logs | `/var/log/nginx/nesma.access.log` · `/var/log/nginx/nesma.error.log` |
| Certificate status | `certbot certificates` |
| Test renewal | `certbot renew --dry-run` |

Certificates renew automatically (certbot timer); a renewal test passed on 26 Nov 2026.
HTTP redirects to HTTPS. Upload limit: 15 MB.

## 5. Folder structure (server)

```
/var/www/nesma/                      owner nesma, group www-data
├── app/                             git checkout of the repository (branch main)
│   ├── .env                         production settings + secrets (chmod 600)
│   ├── config/                      Django settings, urls, wsgi
│   ├── superadmin/                  admin panel app (models, views, PDF export, migrations)
│   ├── website/                     public REST API app
│   ├── templates/                   admin + email templates
│   ├── deploy/                      setup, migration, deploy and backup scripts, guides
│   └── manage.py
├── venv/                            Python virtual environment
├── static/                          collectstatic output - served by Nginx (cached 1 year)
├── media/                           uploads: blogs/ public, careers/ CVs admin-only
└── cache/                           spare (cache uses Redis)
```

Other files on the server that belong to NIT:

| Path | What |
|------|------|
| `/etc/systemd/system/nesma.service` | Gunicorn service |
| `/run/nesma/gunicorn.sock` | Unix socket between Nginx and Gunicorn (no TCP port) |
| `/etc/nginx/sites-available/nesma-admin.nesmainfrastructure.com` | Nginx site, main domain (incl. SSL) |
| `/etc/nginx/sites-available/nesma` | Nginx site, old domain nit-admin.zakhf.com |
| `/etc/nginx/sites-available/default` | refuses unknown hostnames |
| `/etc/nginx/conf.d/nesma-old-server-proxy.conf` | temporary: real visitor IPs for traffic forwarded by the old server |
| `/etc/letsencrypt/live/<domain>/` | SSL certificates |
| `/etc/sudoers.d/nesma` | `nesma` may only restart / check its own service |
| `/etc/cron.daily/nesma-backup` | daily backup job |
| `/home/nesma/.ssh/authorized_keys` | restricted CI deploy key |

## 6. Application service (Gunicorn)

| Task | Command (as root) |
|------|-------------------|
| Status | `systemctl status nesma` |
| Restart (after .env change) | `systemctl restart nesma` |
| Live logs | `journalctl -u nesma -f` |
| Last 100 log lines | `journalctl -u nesma -n 100 --no-pager` |

Gunicorn runs 3 workers x 2 threads, 60 s timeout, workers recycled every ~1000 requests. Starts at boot.

## 7. Database (PostgreSQL 16)

| Task | Command (as root) |
|------|-------------------|
| Open psql | `sudo -u postgres psql nesma_db` |
| Size | `sudo -u postgres psql -c "SELECT pg_size_pretty(pg_database_size('nesma_db'))"` |
| Manual dump | `sudo -u postgres pg_dump --no-owner nesma_db \| gzip > /root/nesma_$(date +%F).sql.gz` |
| Restore a dump | `gunzip -c FILE.sql.gz \| sudo -u postgres psql nesma_db` |

## 8. Django management commands

Run from root (settings are read from `/var/www/nesma/app/.env`):

```bash
DJ="sudo -u nesma /var/www/nesma/venv/bin/python /var/www/nesma/app/manage.py"
$DJ createsuperuser                 # email is required - the admin signs in with email
$DJ changepassword USERNAME
$DJ migrate
$DJ collectstatic --noinput
$DJ check --deploy
$DJ shell
```

Clear only NIT's cache: `redis-cli -n 7 FLUSHDB`

## 9. Environment variables (.env)

| Variable | Purpose / current value |
|----------|-------------------------|
| `SECRET_KEY` | Django secret (generated on the server) |
| `DEBUG` | `False` |
| `ALLOWED_HOSTS` / `CSRF_TRUSTED_ORIGINS` | `admin.nesmainfrastructure.com` and `nit-admin.zakhf.com` |
| `DATABASE_URL` | PostgreSQL connection (contains the DB password) |
| `CACHE_URL` / `CACHE_KEY_PREFIX` | Redis db 7 / `nesma` |
| `CORS_ALLOW_ALL_ORIGINS` | `True` = any website may call the API |
| `SITE_URL` | `https://admin.nesmainfrastructure.com` - links in notification emails |
| `MEDIA_DOMAIN` | `https://nit-admin.zakhf.com` - host used in image URLs (see section 4) |
| `STATIC_ROOT` / `MEDIA_ROOT` | `/var/www/nesma/static` / `/var/www/nesma/media` |
| `EMAIL_*` | Gmail SMTP for enquiry / career notifications |
| `ADMIN_NOTIFICATION_EMAIL` | receives enquiries and applications |
| `SUBMISSION_THROTTLE_RATE` | form limit per visitor (default `10/hour`) |
| `CV_MAX_SIZE_MB` / `PDF_EXPORT_MAX_ROWS` | upload and export limits |
| `SECURE_SSL_REDIRECT` / `SECURE_HSTS_SECONDS` | HTTPS enforcement |

After editing `.env`: `systemctl restart nesma`.

## 10. CI/CD - automatic deploys

Workflow: `.github/workflows/ci-cd.yml`

1. Every push and pull request to `main`: Django checks, migration check and the full test suite on PostgreSQL 16.
2. Push to `main` with green tests: GitHub validates the deploy key, connects to the server as `nesma`
   (server host key pinned) and runs `deploy/deploy.sh`.
3. `deploy.sh`: pull `main` → `pip install` → `check --deploy` → `migrate` → `collectstatic` → restart →
   health check. If the app is not healthy, the previous version is restored automatically
   (database migrations are not reversed - keep migrations backward compatible).

| GitHub secret | Value |
|---------------|-------|
| `HOST` | `2.24.157.248` |
| `USERNAME` | `nesma` |
| `SSH_KEY` | private key `~/.ssh/nesma_deploy_prod` |
| `SSH_HOST_KEY` | `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIHC6SNChOhMfFurKm0+PgKxJuH7pZOMbeHYc3qVmT3dJ` |

Repository variable `PRODUCTION_URL` = `https://admin.nesmainfrastructure.com`.

Manual deploy (same as CI): `sudo -u nesma bash /var/www/nesma/app/deploy/deploy.sh`

Roll back to an older version by hand:

```bash
sudo -u nesma git -C /var/www/nesma/app reset --hard <commit>
systemctl restart nesma
```

## 11. Backups

`/etc/cron.daily/nesma-backup` runs every night and keeps 14 days in `/var/backups/nesma/`:
`nesma_db_YYYY-MM-DD.sql.gz` (database) and `nesma_media_YYYY-MM-DD.tar.gz` (uploads).
Run now: `/etc/cron.daily/nesma-backup`.

These backups are on the same server. Also turn on Hostinger's VPS backups (hPanel → VPS → Backups) and copy
`/var/backups/nesma` to another place regularly.

## 12. Troubleshooting

| Symptom | Check |
|---------|-------|
| 502 Bad Gateway | `systemctl status nesma` and `journalctl -u nesma -n 100 --no-pager` |
| 500 error | `journalctl -u nesma -n 100 --no-pager` (Django errors are logged there) |
| Old CSS/JS after deploy | run `collectstatic`; file names are hashed so browsers refresh automatically |
| Images missing | file exists in `/var/www/nesma/media/`? `MEDIA_DOMAIN` in `.env` (section 4) |
| Emails not sent | `EMAIL_*` in `.env`; logs show `Background task ... failed` |
| GitHub deploy failed | Actions log → "Validate SSH key" / "Deploy over SSH"; server: `journalctl -u ssh \| grep nesma` |
| SSH refused | use the Hostinger browser terminal; check the key in `/root/.ssh/authorized_keys` |
| Disk / memory | `df -h` · `free -h` · `du -sh /var/www/nesma/* /var/backups/nesma` |

## 13. Open items

- Frontend: allow `admin.nesmainfrastructure.com` for images and switch the API URL to it, then change `MEDIA_DOMAIN` (section 4).
- Retire the old domain afterwards: remove the forwarding on the previous server `88.222.214.123` and delete
  `/etc/nginx/conf.d/nesma-old-server-proxy.conf` and `/etc/nginx/sites-*/nesma` here.
- Change any password that was shared in chat or documents (Django superuser, server root).
