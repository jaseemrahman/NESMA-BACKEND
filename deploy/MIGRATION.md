# NIT - Server migration runbook

Move the NIT admin + API from the **current server** (`88.222.214.123`) to the **client's Hostinger VPS (KVM 2, Ubuntu 24.04)**,
with all data (database, uploaded images and CVs, SMTP settings) and CI/CD pointing to the new server.

The old server is **only read from** during the whole process, so it stays a ready fallback until you decommission it.

| Tool | Runs on | Does |
|------|---------|------|
| `deploy/server-setup.sh` | new server (root) | hardens the VPS and installs PostgreSQL 16, Redis, Nginx, Gunicorn, SSL, backups and the CI key. Re-runnable |
| `deploy/migrate-data.sh OLD NEW` | your Mac | copies the DB, media and SMTP settings old → new, then verifies row counts and runs a health check. Re-runnable |
| `deploy/deploy.sh` | server (called by CI) | pull → pip → check → migrate → collectstatic → restart → health check → auto-rollback |

---

## 0. Decide the domain

| | A. New domain (recommended) | B. Keep `nit-admin.zakhf.com` |
|---|---|---|
| Example | `nit-admin.<client-domain>` | same as today |
| Test before go-live | fully, with real SSL | health check only, until DNS moves |
| Switch | change the API URL in Vercel, then redeploy the frontend | change the DNS A record |
| Downtime | none | a few minutes (DNS + certificate) |
| Ownership | client owns domain + server | stays on a domain the client does not own |

The rest of this guide uses `$DOMAIN` for the chosen name.

## 1. Preparation (day before)

On your **Mac**:

```bash
# root SSH key on the new server (password asked once)
ssh-copy-id root@NEW_IP

# a NEW deploy key for the client's server (do not reuse the old one)
ssh-keygen -t ed25519 -f ~/.ssh/nesma_deploy_prod -N "" -C "nesma-ci-prod"
```

In the **Hostinger panel** (new VPS):
- OS: Ubuntu 24.04 LTS. Note the IP.
- Firewall (if enabled in hPanel): allow TCP 22, 80, 443.
- Turn on weekly automatic backups / take a snapshot.

DNS:
- **A:** create the record now: `A  $DOMAIN → NEW_IP`, TTL 300.
- **B:** lower the TTL of `nit-admin.zakhf.com` to 300 now, so the switch later spreads in about 5 minutes.

Repository: these scripts must be on `main` (the server clones from GitHub).

## 2. Build the new server

```bash
ssh root@NEW_IP
curl -fsSL https://raw.githubusercontent.com/jaseemrahman/NESMA-BACKEND/main/deploy/server-setup.sh -o setup.sh
DOMAIN=nit-admin.example.com \
LE_EMAIL=you@example.com \
DEPLOY_PUBKEY="ssh-ed25519 AAAA...  nesma-ci-prod" \
bash setup.sh
```

`DEPLOY_PUBKEY` = output of `cat ~/.ssh/nesma_deploy_prod.pub` on your Mac.

What it sets up:
- Ubuntu updates, automatic security updates, 2 GB swap, journald capped at 500 MB.
- ufw firewall (SSH + HTTP/HTTPS only) and fail2ban.
- SSH: key-only login, but only if root already has a key, so you cannot lock yourself out.
- User `nesma` (no password), `/var/www/nesma/{app,venv,static,media}`, a fresh `SECRET_KEY` and DB password. Both are generated on the server and stored only in `.env` (mode 600).
- PostgreSQL `nesma_db` / `nesma_user` and Redis db 7, both localhost only.
- Gunicorn systemd service (Unix socket) and an Nginx site. The SSL certificate is issued automatically once `$DOMAIN` points to the server.
- Daily backup cron (`/var/backups/nesma`, 14 days) and the restricted CI deploy key.

At the end it prints the **DNS record and the exact GitHub secret values** (including `SSH_HOST_KEY`). Keep that output.
Re-running it is safe; `.env` and the database are never overwritten.

## 3. Rehearsal: copy the data

On your **Mac**, from the repository folder:

```bash
bash deploy/migrate-data.sh 88.222.214.123 NEW_IP
```

It exports from the old server, keeps a local copy in `~/nesma-migration/<time>/`, restores on the new server, imports
`EMAIL_*`, `ADMIN_NOTIFICATION_EMAIL`, `CORS_*` and the limits from the old `.env`, then **compares the row count of every table
and the number of media files**. It stops with an error if anything differs.

Test the new server:
- **A:** open `https://$DOMAIN/`, sign in with an existing admin account, and check blogs, images, enquiries, careers (CV download) and the PDF export.
  API: `curl -s https://$DOMAIN/api/career-options/`
- **B:** on the server, `journalctl -u nesma -n 50`. The health check already ran. Full browser test after the DNS switch.

Check that no blog content points at the old domain (images pasted into the editor):

```bash
sudo -u postgres psql nesma_db -c "SELECT id FROM superadmin_blog WHERE content||content_ar||short_description||short_description_ar LIKE '%zakhf.com%'"
```

## 4. Cutover (about 15 minutes, low-traffic time)

1. Tell the admins: **no edits in the admin panel** until you confirm.
2. **Final copy:** `bash deploy/migrate-data.sh 88.222.214.123 NEW_IP`. All counts must match.
3. **Switch traffic:**
   - **A:** in Vercel, set the frontend's API base URL env var to `https://$DOMAIN/api/` and redeploy. Check the live site.
   - **B:** change the A record of `nit-admin.zakhf.com` to `NEW_IP`. When `dig +short nit-admin.zakhf.com` shows the new IP, run on the new server:
     `certbot --nginx -d nit-admin.zakhf.com -m you@example.com --agree-tos --redirect`
4. **Stop the old app** so nothing more is written there:
   `ssh root@88.222.214.123 'systemctl stop nesma && systemctl disable nesma'`. The data stays on disk.
5. **Switch CI/CD.** In GitHub, go to *Settings → Secrets and variables → Actions*:

   | Secret | Value |
   |--------|-------|
   | `HOST` | `NEW_IP` |
   | `USERNAME` | `nesma` |
   | `SSH_KEY` | `pbcopy < ~/.ssh/nesma_deploy_prod` (the whole private key) |
   | `SSH_HOST_KEY` | the `ssh-ed25519 AAAA...` line printed by `server-setup.sh` (`cat /etc/ssh/ssh_host_ed25519_key.pub`) |

   | Variable | Value |
   |----------|-------|
   | `PRODUCTION_URL` | `https://$DOMAIN` |

   Then *Actions → CI/CD → Run workflow*. The deploy job must be green ("health check OK").
6. Tell the admins they can continue. They need to sign in again, because the new server has a new `SECRET_KEY`.

> ⚠️ **Never run `migrate-data.sh` old → new after step 3.** It replaces the new database, and anything submitted
> after the switch would be lost.

## 5. Go-live checklist

- [ ] `https://$DOMAIN/` admin login works (existing accounts)
- [ ] API responds; image URLs in the API use `https://$DOMAIN/media/...` and load
- [ ] Website enquiry form, then the notification email arrives (SMTP imported)
- [ ] Career application with CV, then the CV downloads in the admin; `https://$DOMAIN/media/careers/...` returns 404 (private)
- [ ] PDF export works (EN and AR)
- [ ] `certbot renew --dry-run` passes
- [ ] GitHub Actions deploy green against the new server
- [ ] `/etc/cron.daily/nesma-backup` runs by hand without errors; files appear in `/var/backups/nesma/`

## 6. After go-live

- **Change the Django superuser password** and any password that was ever shared in chat or documents:
  `sudo -u nesma /var/www/nesma/venv/bin/python /var/www/nesma/app/manage.py changepassword <email>`
- Off-site backups: the nightly files live on the same VPS. Enable Hostinger backups, and/or copy `/var/backups/nesma` off the server regularly.
- Update `deploy/HOSTING.md` (IP, domain, secrets table) and the PDF in `docs/` for the client.
- **Option A:** update the domain in `README.md` and point the old domain at the new site or retire it.
- After about 7 days of stable running, decommission NIT on the old server:
  ```bash
  # on the OLD server - removes only NIT, other projects untouched
  rm /home/nesma/.ssh/authorized_keys                  # old CI key
  sudo -u postgres pg_dump nesma_db | gzip > /root/nesma_final_$(date +%F).sql.gz   # last copy, download it
  rm /etc/nginx/sites-enabled/nesma && nginx -t && systemctl reload nginx
  rm /etc/cron.daily/nesma-backup
  ```
- Delete `~/nesma-migration/` on your Mac once the new server has its own backups. It contains CVs (personal data).

## Rollback

| When | How |
|------|-----|
| Before step 3 of the cutover | Nothing to undo: the old server was never changed. |
| After the switch, nothing important written yet | Start the old app (`systemctl enable --now nesma` on the old server), switch DNS / Vercel back, and restore the old CI secrets. |
| After the switch, new data on the new server | Same, but first copy the data back: `bash deploy/migrate-data.sh NEW_IP 88.222.214.123` (the script works in both directions). |
