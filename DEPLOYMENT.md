# Production deployment — tezibusiness.com

The site is a static Vite + React build. In production it runs as one Docker container
(`tezibusiness-web`, unprivileged Nginx) bound to `127.0.0.1:9007` on the VPS. The VPS's
existing host Nginx terminates TLS for `tezibusiness.com` and proxies to that port.
GitHub Actions validates every pull request and deploys every successful push to `main`.

```
browser ──https──> host Nginx (VPS, :443, Let's Encrypt) ──http──> 127.0.0.1:9007 ──> tezibusiness-web :80
                                                                                     (nginx, uid 101, read-only)
```

It shares nothing with the Care or POS containers: its own Compose project (`tezibusiness`),
its own default network, no volumes, no fixed IPs, no published public ports.

## Contents

1. [Files](#1-files)
2. [Configuration and environment variables](#2-configuration-and-environment-variables)
3. [Commands](#3-commands)
4. [VPS setup (one time)](#4-vps-setup-one-time)
5. [GitHub setup (one time)](#5-github-setup-one-time)
6. [First deployment](#6-first-deployment)
7. [DNS and TLS for tezibusiness.com](#7-dns-and-tls-for-tezibusinesscom)
8. [Automatic deployments](#8-automatic-deployments)
9. [Rollback](#9-rollback)
10. [Troubleshooting](#10-troubleshooting)
11. [Limitations and notes](#11-limitations-and-notes)

## 1. Files

| File | Purpose |
| --- | --- |
| `Dockerfile` | Multi-stage build: `node:24-alpine` runs `npm ci` + `npm run build`; `nginxinc/nginx-unprivileged:stable-alpine` serves `dist/` as uid 101. Health check fetches `/` and checks for the app shell. |
| `.dockerignore` | Keeps `.git`, `node_modules`, `dist`, `.env*` and deployment files out of the build context. |
| `docker/nginx/default.conf` | Container Nginx: gzip, long-term caching for hashed `/assets/`, `no-cache` for `index.html`, 404 handling, dotfile blocking, real client IP from the host proxy. |
| `docker/nginx/security-headers.conf` | Security headers included in every location. |
| `compose.yaml` | Service `web`, container `tezibusiness-web`, `127.0.0.1:${TEZI_HTTP_PORT:-9007}:80`, `restart: unless-stopped`, health check, log rotation, read-only filesystem, all capabilities dropped. |
| `.env.example` | Template for the optional, untracked `.env` on the VPS (host port only). |
| `deploy.sh` | Deployment script run on the VPS (by GitHub Actions over SSH, or by hand). |
| `scripts/smoke-test.sh` | HTTP checks used by `deploy.sh` and CI. |
| `.github/workflows/ci-cd.yml` | PR validation; validation + deploy on `main`. |
| `deploy/nginx/tezibusiness.com.http-only.conf` | Host Nginx site, temporary, before the certificate exists. |
| `deploy/nginx/tezibusiness.com.conf` | Host Nginx site, final, with TLS and redirects. |

## 2. Configuration and environment variables

**The application has no environment variables.** It is a single static page with no API calls,
no `import.meta.env` usage and no secrets, so there is nothing to set at build time or run time,
and **no CORS configuration is needed** (it only links to other sites).

If `VITE_*` variables are added later, they are **build-time** values compiled into the public
JavaScript bundle: anyone can read them, so they must never contain secrets. They would have to
be passed into `docker compose build` (build args) and to the CI build step.

Runtime (host) settings for Compose, all optional:

| Variable | Where | Default | Meaning |
| --- | --- | --- | --- |
| `TEZI_HTTP_PORT` | `/var/www/tezibusiness/.env` | `9007` | Host port, always bound to `127.0.0.1`. Change the host Nginx `upstream` if you change this. |
| `TEZI_IMAGE_TAG` | set by `deploy.sh` | `latest` | Image tag (12-char commit SHA). |
| `TEZI_GIT_SHA` | set by `deploy.sh` | `unknown` | Commit stored in the image label. |

`deploy.sh` tunables (environment): `TEZI_HEALTH_TIMEOUT` (default 120 s), `TEZI_KEEP_IMAGES`
(default 3), `TEZI_LOCK_TIMEOUT` (default 900 s), `TEZI_BUILD_PULL` (`1` default; `0` skips
refreshing base images, e.g. while Docker Hub is unavailable).

## 3. Commands

Local development is unchanged (`npm run dev`, `npm run build`, `npm run lint`, see `README.md`).

Build and run the production container locally (needs Docker with Compose v2):

```bash
docker compose build web                 # builds tezibusiness-web:latest
docker compose up -d web                 # serves on http://127.0.0.1:9007
docker compose ps                        # STATUS should become "(healthy)"
scripts/smoke-test.sh                    # HTTP checks against http://127.0.0.1:9007
docker compose down
```

On the VPS (as the deploy user):

```bash
/var/www/tezibusiness/deploy.sh                    # deploy latest origin/main
/var/www/tezibusiness/deploy.sh --ref <commit-sha> # deploy a specific commit on main (rollback)
/var/www/tezibusiness/deploy.sh --status           # what is deployed, rollback images, history
```

What `deploy.sh` does, in order:

1. `cd` to its own directory (the repository), takes an exclusive lock (`.git/tezi-deploy.lock`, `flock`) so two deployments never overlap.
2. Refuses to continue if the working tree has tracked or untracked changes (ignored files such as `.env` are fine).
3. `git fetch origin main`, resolves the requested commit (default `origin/main`) and refuses any commit that is not on `origin/main`.
4. `git checkout --detach <sha>`.
5. `docker compose build --pull web` → image `tezibusiness-web:<sha12>`. If the build fails, the checkout is restored and the running site is untouched.
6. `docker compose up -d --no-deps --no-build web` (only this service is recreated).
7. Waits for the Docker health check to be `healthy`, then runs `scripts/smoke-test.sh` against `127.0.0.1:9007`.
8. On failure: prints diagnostics (compose status, health log, last 50 log lines), starts the previous image again, waits for it to be healthy, removes the bad image, restores the previous checkout and **exits 1** — the GitHub job is marked failed.
9. On success: tags the image `latest`, removes old `tezibusiness-web:*` images beyond the newest 3 (never other images; no `docker system prune`), records the result in `.git/tezi-deploy-history.log`, prints the commit SHA, image ID and health.

## 4. VPS setup (one time)

Assumptions: Ubuntu/Debian VPS, Docker Engine with the Compose v2 plugin already installed (the
Care/POS containers run there), host Nginx already serving those apps, and certbot available.
Run as an admin user with sudo. Replace nothing unless noted.

### 4.1 Check prerequisites

```bash
docker version --format '{{.Server.Version}}'      # Docker Engine 23+ recommended
docker compose version                             # Compose v2 plugin required
nginx -v
sudo apt-get update && sudo apt-get install -y git curl util-linux   # util-linux provides flock
sudo ss -ltnp 'sport = :9007'                      # must print nothing (port free)
```

If 9007 is taken, pick another port and set `TEZI_HTTP_PORT` in step 4.3 and in the host Nginx
config.

### 4.2 Create a dedicated deploy user

```bash
sudo adduser --disabled-password --gecos "tezibusiness deploy" tezideploy
sudo usermod -aG docker tezideploy
sudo install -d -o tezideploy -g tezideploy -m 755 /var/www/tezibusiness
```

Minimum permissions: membership of the `docker` group (to build and run its container) and
ownership of `/var/www/tezibusiness`. It needs no sudo. **Note:** access to the Docker socket is
effectively root-equivalent on that host. That is why the CI key is restricted in 4.4 to running
`deploy.sh` only, and why `deploy.sh` only deploys commits that are on `origin/main`.

If `/etc/ssh/sshd_config` uses `AllowUsers`/`AllowGroups`, add `tezideploy` and
`sudo systemctl reload ssh`.

### 4.3 Clone the repository (deployment directory)

The deployment directory is **`/var/www/tezibusiness`**. The workflow uses it unless the repository
variable `VPS_DEPLOY_PATH` says otherwise (section 5.2).

```bash
sudo -iu tezideploy git clone https://github.com/nabww/tezibusiness.git /var/www/tezibusiness
# Optional, only to change the port:
sudo -iu tezideploy sh -c 'cp /var/www/tezibusiness/.env.example /var/www/tezibusiness/.env && nano /var/www/tezibusiness/.env'
```

The repository is public, so HTTPS clone needs no credentials. If it becomes private, add a
read-only **deploy key** on the VPS (`ssh-keygen -t ed25519` as `tezideploy`, add the public key
under GitHub → Settings → Deploy keys, no write access) and switch the remote:
`git -C /var/www/tezibusiness remote set-url origin git@github.com:nabww/tezibusiness.git`.

Never edit files in `/var/www/tezibusiness` by hand: `deploy.sh` refuses to deploy over local changes.

### 4.4 SSH key for GitHub Actions

Generate the key on your own computer (not on the VPS), with no passphrase:

```bash
ssh-keygen -t ed25519 -N '' -C 'github-actions-tezibusiness-deploy' -f ./tezi_deploy
```

Install the **public** key on the VPS with a forced command, so the key can only run `deploy.sh`
(no shell, no port forwarding):

```bash
sudo install -d -o tezideploy -g tezideploy -m 700 /home/tezideploy/.ssh
echo "restrict,command=\"/var/www/tezibusiness/deploy.sh --ssh-forced-command\" $(cat tezi_deploy.pub)" \
  | sudo tee -a /home/tezideploy/.ssh/authorized_keys >/dev/null
sudo chown tezideploy:tezideploy /home/tezideploy/.ssh/authorized_keys
sudo chmod 600 /home/tezideploy/.ssh/authorized_keys
```

(Run the `echo` where `tezi_deploy.pub` is, or paste the key text in place of `$(cat …)`.)
With the forced command, the only accepted remote commands are `…/deploy.sh`,
`…/deploy.sh --ref <40-char sha>` and `…/deploy.sh --status`; anything else is rejected.
If you set a different `VPS_DEPLOY_PATH`, use that path in `command="…"`.

The private key `tezi_deploy` goes into the `VPS_SSH_PRIVATE_KEY` secret (section 5); delete
your local copy afterwards.

### 4.5 Pinned host key (`VPS_SSH_KNOWN_HOSTS`)

Get the VPS's real host key fingerprints **from the server itself** (provider web console or an
SSH session you already trust):

```bash
for f in /etc/ssh/ssh_host_*_key.pub; do ssh-keygen -lf "$f"; done
```

On your computer, scan the key using exactly the same host value you will put in `VPS_HOST`
(use the VPS IP address, not `tezibusiness.com`, so the DNS change does not matter):

```bash
ssh-keyscan -t ed25519 203.0.113.10 > tezi_known_hosts            # port 22
# ssh-keyscan -t ed25519 -p 2222 203.0.113.10 > tezi_known_hosts  # non-standard port -> "[ip]:2222 ..."
ssh-keygen -lf tezi_known_hosts
```

**Only continue if the SHA256 fingerprint printed by the last command matches the one from the
server.** The content of `tezi_known_hosts` (one line) is the `VPS_SSH_KNOWN_HOSTS` secret. The
workflow uses `StrictHostKeyChecking yes` with only this file, so a changed or spoofed host key
makes the deployment fail instead of connecting.

## 5. GitHub setup (one time)

### 5.1 Secrets

GitHub → repository **Settings → Secrets and variables → Actions → New repository secret**, or
with the GitHub CLI from the folder holding the files:

| Secret | Value |
| --- | --- |
| `VPS_HOST` | VPS IP address (must match the host in `VPS_SSH_KNOWN_HOSTS`) |
| `VPS_USER` | `tezideploy` |
| `VPS_SSH_PRIVATE_KEY` | full content of `tezi_deploy` (including the `BEGIN`/`END` lines) |
| `VPS_SSH_KNOWN_HOSTS` | content of `tezi_known_hosts` |

```bash
gh secret set VPS_HOST --repo nabww/tezibusiness --body '203.0.113.10'
gh secret set VPS_USER --repo nabww/tezibusiness --body 'tezideploy'
gh secret set VPS_SSH_PRIVATE_KEY --repo nabww/tezibusiness < tezi_deploy
gh secret set VPS_SSH_KNOWN_HOSTS --repo nabww/tezibusiness < tezi_known_hosts
rm -f tezi_deploy       # the private key now only lives in GitHub; keep tezi_deploy.pub
```

Never commit these values or any `.env` file. The workflow never prints them (it only logs the
public host-key fingerprints).

### 5.2 Optional repository variables

**Settings → Secrets and variables → Actions → Variables**:

| Variable | Default | When to set |
| --- | --- | --- |
| `VPS_DEPLOY_PATH` | `/var/www/tezibusiness` | If you cloned somewhere else (must match `command="…"` in `authorized_keys`). |
| `VPS_SSH_PORT` | `22` | If SSH listens on another port. |

### 5.3 Environment and branch protection (recommended)

- The deploy job uses the environment **`production`** (created automatically on first run). Under
  **Settings → Environments → production** you can add required reviewers or restrict it to the
  `main` branch.
- **Settings → Branches → Add rule for `main`**: require a pull request and require the status
  check **"Validate (lint, build, container)"** so nothing is merged without passing validation.
- **Settings → Actions → General → Workflow permissions**: "Read repository contents" is enough;
  the workflow itself requests only `contents: read`.

## 6. First deployment

Do sections 4 and 5 first, then:

1. **Commit the deployment files** (they are not committed yet) on a branch and open a pull
   request into `main`. The **CI/CD → Validate** job runs: lint, build, Docker image build,
   container health check and HTTP smoke test. No deployment happens for the PR.
2. **Merge** the pull request. The push to `main` runs validation again and then **Deploy to VPS**,
   which runs `/var/www/tezibusiness/deploy.sh --ref <merge-commit-sha>` over SSH.
   (Alternative: after merging, run it yourself once with
   `sudo -iu tezideploy /var/www/tezibusiness/deploy.sh` to watch the first build.)
3. Check on the VPS:
   ```bash
   docker ps --filter name=tezibusiness-web        # STATUS "(healthy)"
   sudo -iu tezideploy /var/www/tezibusiness/deploy.sh --status
   curl -sI http://127.0.0.1:9007/ | head -n 5
   ```
4. Set up host Nginx and DNS/TLS (section 7).

## 7. DNS and TLS for tezibusiness.com

Today the domain points at shared hosting (Apache, with its own Let's Encrypt certificate). Moving
it to the VPS is a DNS change plus a new certificate on the VPS.

### 7.1 Before changing DNS

1. In the DNS provider, **lower the TTL** of the `tezibusiness.com` and `www` records to 300
   seconds, at least one old-TTL period before the switch.
2. Install the temporary HTTP site on the VPS:
   ```bash
   cd /var/www/tezibusiness
   sudo cp deploy/nginx/tezibusiness.com.http-only.conf /etc/nginx/sites-available/tezibusiness.com
   sudo ln -s /etc/nginx/sites-available/tezibusiness.com /etc/nginx/sites-enabled/tezibusiness.com
   sudo nginx -t && sudo systemctl reload nginx
   ```
   (If the VPS has IPv6 disabled, delete the `listen [::]:…` lines first or `nginx -t` fails.
   If the server uses `/etc/nginx/conf.d/*.conf` instead of `sites-enabled`, copy the file to
   `/etc/nginx/conf.d/tezibusiness.com.conf`.)
3. Test the VPS before switching DNS, from your computer:
   ```bash
   curl -sI --resolve tezibusiness.com:80:203.0.113.10 http://tezibusiness.com/ | head -n 3
   ```

### 7.2 Switch DNS

At the DNS provider for `tezibusiness.com`:

| Type | Name | Value |
| --- | --- | --- |
| `A` | `@` (tezibusiness.com) | VPS IPv4 |
| `A` | `www` | VPS IPv4 (or `CNAME www → tezibusiness.com`) |
| `AAAA` | `@`, `www` | VPS IPv6 if it has one and Nginx listens on `[::]`; otherwise **delete** AAAA records pointing at the old host |

- **Do not touch `MX`, `TXT` (SPF/DKIM/DMARC) or other records**: email may still be hosted by
  the shared-hosting provider.
- If a `CAA` record exists, it must allow `letsencrypt.org`.

Wait until public resolvers return the VPS IP:

```bash
dig +short tezibusiness.com @1.1.1.1; dig +short www.tezibusiness.com @8.8.8.8
```

### 7.3 Issue the certificate and switch to HTTPS

```bash
sudo apt-get install -y certbot python3-certbot-nginx     # if not installed yet
sudo certbot certonly --nginx -d tezibusiness.com -d www.tezibusiness.com
sudo cp /var/www/tezibusiness/deploy/nginx/tezibusiness.com.conf /etc/nginx/sites-available/tezibusiness.com
sudo nginx -t && sudo systemctl reload nginx
sudo certbot renew --dry-run                               # renewal works unattended
```

`certonly --nginx` only adds a temporary challenge and does not rewrite the site file, so the
committed config stays the source of truth. Renewals run from certbot's systemd timer.

Between the DNS switch and the certificate, visitors that already resolve to the VPS can reach
the site over HTTP but not HTTPS, so run 7.3 as soon as 7.2 propagates (minutes with TTL 300).
Leave the old shared hosting in place for a day or two in case of rollback, then remove it.

### 7.4 Verify

```bash
curl -sI http://tezibusiness.com/       | grep -iE '^(HTTP|location)'   # 301 -> https://tezibusiness.com/
curl -sI https://www.tezibusiness.com/  | grep -iE '^(HTTP|location)'   # 301 -> https://tezibusiness.com/
curl -sI https://tezibusiness.com/      | grep -iE '^(HTTP|strict|cache-control)'   # 200, HSTS, no-cache
```

## 8. Automatic deployments

`.github/workflows/ci-cd.yml`:

| Event | Jobs |
| --- | --- |
| Pull request into `main` (opened / updated) | **Validate** only. A newer push to the same PR cancels the older run. Never deploys and never receives the VPS secrets. |
| Push to `main` (including merging a PR) | **Validate**, then **Deploy to VPS** only if validation passed. |
| Actions → CI/CD → *Run workflow* on `main` | Same as a push: validate and redeploy. |

Validation: `npm ci`, `npm run lint`, `npm run typecheck` and `npm test` if those scripts exist
(they do not today), `npm run build`, `docker compose config`, image build, container start until
`healthy`, `scripts/smoke-test.sh`.

Deploy: writes the key and pinned `known_hosts` to the runner with `0600` permissions, connects
with `StrictHostKeyChecking yes`, runs `"$VPS_DEPLOY_PATH/deploy.sh --ref <commit sha>"`, and
removes the key afterwards. The job fails if `deploy.sh` exits non-zero (including when it rolled
back to the previous version).

No overlap: runs on `main` are queued in the `ci-cd-refs/heads/main` group, the deploy job is in
the `deploy-production` group with `cancel-in-progress: false`, and `deploy.sh` holds a `flock`
lock on the server. When several merges land quickly, GitHub keeps only the newest pending run;
since `main` is cumulative, the newest commit includes the skipped ones.

Actions are pinned to full commit SHAs (`actions/checkout` v7.0.1, `actions/setup-node` v7.1.0);
SSH uses the runner's OpenSSH, no third-party action. The token permission is `contents: read`.

## 9. Rollback

`deploy.sh` already rolls back automatically when a new version fails its health check. To roll
back a version that is healthy but wrong:

**Preferred — revert in Git:** revert the bad commit on `main` (`git revert <sha>`, via a PR).
The merge deploys the fixed state automatically and `main` stays the truth.

**Fast — previous image already on the VPS (seconds, no build):**

```bash
sudo -iu tezideploy
cd /var/www/tezibusiness
./deploy.sh --status                                  # lists tezibusiness-web:<sha12> images and history
TEZI_IMAGE_TAG=<sha12> docker compose up -d --no-deps --no-build web
docker ps --filter name=tezibusiness-web              # wait for "(healthy)"
scripts/smoke-test.sh
```

The next push to `main` deploys `main` again, so follow up with a revert.

**Rebuild an older commit:** `./deploy.sh --ref <full-sha>` (must be a commit on `main`), or in
GitHub open an older successful **CI/CD** run on `main` and **Re-run jobs**, which deploys that
run's commit.

## 10. Troubleshooting

Where to look:

```bash
docker ps -a --filter name=tezibusiness-web
docker logs --tail 100 tezibusiness-web                       # container Nginx (access + errors)
docker inspect --format '{{json .State.Health}}' tezibusiness-web
sudo -iu tezideploy /var/www/tezibusiness/deploy.sh --status
tail -n 20 /var/www/tezibusiness/.git/tezi-deploy-history.log
sudo tail -n 50 /var/log/nginx/tezibusiness.error.log         # host Nginx
```

The GitHub Actions log of **Deploy to VPS** contains the complete `deploy.sh` output, including the
diagnostics block on failure.

| Symptom | Cause / fix |
| --- | --- |
| `Host key verification failed` / `REMOTE HOST IDENTIFICATION HAS CHANGED` | `VPS_SSH_KNOWN_HOSTS` does not match. Re-check the fingerprint on the server (4.5). Never just replace it with whatever `ssh-keyscan` returns without comparing. |
| `VPS_SSH_KNOWN_HOSTS has no entry for the configured host/port` | Scan with the same value as `VPS_HOST` (and `-p` for non-22 ports). |
| `Permission denied (publickey)` | Public key missing/wrong in `/home/tezideploy/.ssh/authorized_keys`, wrong permissions (700 dir / 600 file), wrong `VPS_USER`, or `AllowUsers` in `sshd_config`. |
| `rejected SSH command` | `VPS_DEPLOY_PATH` and the `command="…"` path differ, or a manual SSH command other than `deploy.sh` was sent with the CI key. |
| `cannot talk to the Docker daemon` | `tezideploy` not in the `docker` group (log in again after `usermod`). |
| `working tree … has local changes` | Someone edited files on the VPS. Inspect with `git -C /var/www/tezibusiness status`/`diff`, then remove or `git stash` them. |
| `commit … is not on origin/main` | Only commits reachable from `main` can be deployed. |
| Build fails pulling `node`/`nginx` images (rate limit, Docker Hub outage) | Retry later, or run once with `TEZI_BUILD_PULL=0 ./deploy.sh` to use cached base images. The live site is untouched when a build fails. |
| `port is already allocated` | Another process uses 9007: `sudo ss -ltnp 'sport = :9007'`. Choose another `TEZI_HTTP_PORT` and update the host Nginx upstream. |
| Container `unhealthy` | `docker logs tezibusiness-web`; the health check runs `wget http://127.0.0.1/` inside the container and expects `<div id="root">` in the page. |
| 502 Bad Gateway from host Nginx | Container not running or wrong port: `docker ps`, `curl -I http://127.0.0.1:9007/`. |
| Redirect loop | Something else (e.g. a CDN in "flexible SSL" mode) talks HTTP to the VPS. Use full TLS to the origin. |
| Deploy waits on "another deployment is running" | A deployment is in progress; the lock is released automatically when that process ends. |

## 11. Limitations and notes

- The base images use moving tags (`node:24-alpine`, `nginxinc/nginx-unprivileged:stable-alpine`)
  and `deploy.sh` pulls them on every build, so security fixes arrive with each deployment. For
  bit-for-bit reproducible builds, pass `--build-arg NGINX_IMAGE=…@sha256:…` / `NODE_IMAGE=…`.
- The repository has no test or type-check scripts (plain JSX). CI runs them automatically if
  `test` or `typecheck` scripts are added to `package.json`.
- `npm run lint` currently reports 5 warnings (`react/only-export-components`), no errors.
- `public/.htaccess` is kept for the old shared hosting but is removed from the Docker image;
  its redirects/caching/headers are implemented by the container and host Nginx configs.
- Unknown paths return HTTP 404 with the homepage as the body (same as before). The site has
  no client-side router, so there is no SPA fallback.
- Requests made from the VPS itself through the host proxy appear in the host Nginx log but
  not in the container log (loopback addresses are not logged there, to keep health checks out).
