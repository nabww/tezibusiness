# tezibusiness.com: server and GitHub setup, step by step

Follow the steps in order. Each step says **where** to run it:

- 🖥️ **Mac**: a terminal on your computer, inside the `tezibusiness` project folder
- 🐧 **Server**: an SSH session on the VPS, as your usual admin user (one with `sudo`)
- 🌐 **GitHub**: the repository website, https://github.com/nabww/tezibusiness
- 🌍 **DNS**: wherever the `tezibusiness.com` domain is managed

Before you start, replace `YOUR_VPS_IP` everywhere below with the VPS's public IPv4 address.

Overview:

1. Check the server
2. Create the deploy user
3. Clone the repository on the server
4. Create the GitHub Actions SSH key (Mac)
5. Allow that key on the server, limited to deploying
6. Get and verify the server's host key (Mac + server)
7. Add the GitHub secrets
8. GitHub settings: environment and branch protection
9. Commit and push the deployment files
10. First deployment and check
11. Temporary Nginx site (HTTP)
12. DNS
13. SSL certificate and final Nginx site
14. Final checks
15. Everyday use, rollback and logs

---

## 1. Check the server 🐧

```bash
docker version --format '{{.Server.Version}}'   # should print a version (23 or newer is best)
docker compose version                          # must work: "Docker Compose version v2..."
nginx -v                                        # host Nginx that already serves Care/POS
sudo apt-get update
sudo apt-get install -y git curl util-linux     # util-linux gives the 'flock' command
sudo ss -ltnp 'sport = :9007'                   # must print nothing (port 9007 is free)
```

- If `docker compose version` fails: `sudo apt-get install -y docker-compose-plugin`
- If port 9007 is already used, choose another free port (for example 9017) and see the note in step 3.

## 2. Create the deploy user 🐧

```bash
sudo adduser --disabled-password --gecos "tezibusiness deploy" tezideploy
sudo usermod -aG docker tezideploy
sudo install -d -o tezideploy -g tezideploy -m 755 /var/www/tezibusiness
```

Check:

```bash
sudo -iu tezideploy docker ps     # must list containers, not "permission denied"
```

If `/etc/ssh/sshd_config` has an `AllowUsers` line, add `tezideploy` to it, then:

```bash
sudo sshd -t && sudo systemctl reload ssh
```

## 3. Clone the repository on the server 🐧

The site lives in `/var/www/tezibusiness`, next to your other sites. Nginx does **not** serve
these files directly (the container does), so first make sure no existing Nginx site uses the
whole `/var/www` folder as its web root. Otherwise `.git` and `.env` in the new folder could be
downloadable:

```bash
sudo grep -rnE 'root\s+/var/www/?;' /etc/nginx/   # must print nothing
```

If it prints a line, tell me before continuing.

```bash
sudo install -d -o tezideploy -g tezideploy -m 755 /var/www/tezibusiness   # skip if it already exists
sudo -iu tezideploy git clone https://github.com/nabww/tezibusiness.git /var/www/tezibusiness
```

Only if you had to choose a different port in step 1:

```bash
sudo -iu tezideploy sh -c 'echo "TEZI_HTTP_PORT=9017" > /var/www/tezibusiness/.env'
```

(Then use that port instead of `9007` in steps 11 and 13.)

> Never edit files inside `/var/www/tezibusiness` by hand. The deploy script refuses to run if it
> finds local changes there.

## 4. Create the GitHub Actions SSH key 🖥️

Run this on your Mac, **outside** the project folder so the key can never be committed:

```bash
cd ~
ssh-keygen -t ed25519 -N '' -C 'github-actions-tezibusiness-deploy' -f ~/tezi_deploy
cat ~/tezi_deploy.pub        # copy this one line, you need it in step 5
```

This creates `~/tezi_deploy` (private key, for GitHub only) and `~/tezi_deploy.pub` (public key, for the server).

## 5. Allow that key on the server, limited to deploying 🐧

Paste the public key line from step 4 in place of `PASTE_PUBLIC_KEY_HERE` (it starts with `ssh-ed25519`):

```bash
PUBKEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDFUOT6OJxWh1Lh3u/EICUN/ctZD3LpNbqdSgHfkNHFq github-actions-tezibusiness-deploy'
sudo install -d -o tezideploy -g tezideploy -m 700 /home/tezideploy/.ssh
echo "restrict,command=\"/var/www/tezibusiness/deploy.sh --ssh-forced-command\" $PUBKEY" \
  | sudo tee -a /home/tezideploy/.ssh/authorized_keys >/dev/null
sudo chown tezideploy:tezideploy /home/tezideploy/.ssh/authorized_keys
sudo chmod 600 /home/tezideploy/.ssh/authorized_keys
sudo cat /home/tezideploy/.ssh/authorized_keys
```

The last command should show one line that starts with
`restrict,command="/var/www/tezibusiness/deploy.sh --ssh-forced-command" ssh-ed25519 ...`.

This key can now only run the deploy script. It cannot open a shell or forward ports.

## 6. Get and verify the server's host key 🐧 + 🖥️

This lets GitHub Actions check it is talking to your real server.

**6a. On the server** 🐧, print the real fingerprint:

```bash
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

Note the `SHA256:...` value.

**6b. On your Mac** 🖥️:

```bash
cd ~
ssh-keyscan -t ed25519 YOUR_VPS_IP > ~/tezi_known_hosts
ssh-keygen -lf ~/tezi_known_hosts
```

**The `SHA256:...` values from 6a and 6b must be identical.** If they differ, stop: you are not
talking to your server.

If SSH uses a port other than 22 (for example 2222), use
`ssh-keyscan -t ed25519 -p 2222 YOUR_VPS_IP > ~/tezi_known_hosts` instead.

**6c. Test the key from your Mac** 🖥️ (optional, recommended):

```bash
ssh -i ~/tezi_deploy -o UserKnownHostsFile=~/tezi_known_hosts -o StrictHostKeyChecking=yes \
  tezideploy@YOUR_VPS_IP /var/www/tezibusiness/deploy.sh --status
```

It should print `repository: /var/www/tezibusiness` and some status lines. Nothing is deployed yet,
so empty image lists are normal at this point. (Before step 9 the clone has no `deploy.sh` yet,
so this test only works after step 9 is merged. You can come back to it then.)

## 7. Add the GitHub secrets 🌐 (or 🖥️ with the `gh` CLI)

**Option A: website.** Go to **Settings → Secrets and variables → Actions → New repository secret**
and add these four:

| Name | Value |
| --- | --- |
| `VPS_HOST` | `YOUR_VPS_IP` (the same IP used in step 6b) |
| `VPS_USER` | `tezideploy` |
| `VPS_SSH_PRIVATE_KEY` | the full content of `~/tezi_deploy`, including the `-----BEGIN` and `-----END` lines (`cat ~/tezi_deploy` to see it) |
| `VPS_SSH_KNOWN_HOSTS` | the full content of `~/tezi_known_hosts` (`cat ~/tezi_known_hosts`) |

**Option B: GitHub CLI** 🖥️ (needs `gh auth login` first):

```bash
gh secret set VPS_HOST            --repo nabww/tezibusiness --body 'YOUR_VPS_IP'
gh secret set VPS_USER            --repo nabww/tezibusiness --body 'tezideploy'
gh secret set VPS_SSH_PRIVATE_KEY --repo nabww/tezibusiness < ~/tezi_deploy
gh secret set VPS_SSH_KNOWN_HOSTS --repo nabww/tezibusiness < ~/tezi_known_hosts
```

**Variables (only if needed).** Under **Settings → Secrets and variables → Actions → Variables**:

| Name | Add it only if |
| --- | --- |
| `VPS_SSH_PORT` | SSH is not on port 22 (value: the port number) |
| `VPS_DEPLOY_PATH` | you cloned somewhere other than `/var/www/tezibusiness` (then also change the path in step 5) |

When the secrets are saved, delete the private key from your Mac:

```bash
rm ~/tezi_deploy
```

(If you ever lose it, make a new key: repeat steps 4, 5 and update `VPS_SSH_PRIVATE_KEY`.)

## 8. GitHub settings 🌐

1. **Settings → Actions → General → Workflow permissions**: choose
   *Read repository contents and packages permissions*, then Save.
2. **Settings → Environments → New environment** named `production` (it is also created
   automatically on the first deploy). Optional: add yourself as *Required reviewer* if you want
   to approve every deployment, and under *Deployment branches* allow only `main`.
3. **Settings → Branches → Add branch protection rule** (or *Rules → Rulesets*) for `main`:
   - Require a pull request before merging
   - Require status checks to pass → add **`Validate (lint, build, container)`**
     (it appears in the list after the workflow has run once, i.e. after step 9)

## 9. Commit and push the deployment files 🖥️

In the project folder on your Mac:

```bash
cd ~/Documents/Projects/tezibusiness
git checkout -b deploy/docker-ci
git add .
git add --chmod=+x deploy.sh scripts/smoke-test.sh
git status                     # check that no .env or key files are listed
git commit -m "Add Docker production setup, deploy script and CI/CD"
git push -u origin deploy/docker-ci
```

Then on GitHub 🌐 open a **Pull request** from `deploy/docker-ci` into `main`.

- The **CI/CD → Validate** job runs (lint, build, Docker image, health check). It does **not** deploy.
- When it is green, **merge** the pull request.
- The merge triggers **Validate** again, then **Deploy to VPS**.

Watch it under the **Actions** tab. The first deploy takes a few minutes because the server
downloads the base images.

## 10. First deployment check 🐧

```bash
docker ps --filter name=tezibusiness-web              # STATUS should say "(healthy)"
sudo -iu tezideploy /var/www/tezibusiness/deploy.sh --status
curl -sI http://127.0.0.1:9007/ | head -n 3           # HTTP/1.1 200 OK
```

If the GitHub deploy failed, you can also run it by hand to see everything:

```bash
sudo -iu tezideploy /var/www/tezibusiness/deploy.sh
```

## 11. Temporary Nginx site (HTTP) 🐧

This makes the host Nginx forward `tezibusiness.com` to the container, before SSL exists.

```bash
sudo cp /var/www/tezibusiness/deploy/nginx/tezibusiness.com.http-only.conf /etc/nginx/sites-available/tezibusiness.com
sudo ln -s /etc/nginx/sites-available/tezibusiness.com /etc/nginx/sites-enabled/tezibusiness.com
sudo nginx -t
sudo systemctl reload nginx
```

- If `nginx -t` complains about `[::]:80` (`Address family not supported`), the server has no
  IPv6. Remove those lines and test again:
  ```bash
  sudo sed -i '/\[::\]/d' /etc/nginx/sites-available/tezibusiness.com
  sudo nginx -t && sudo systemctl reload nginx
  ```
- If your server has no `sites-available`/`sites-enabled` folders, copy the file to
  `/etc/nginx/conf.d/tezibusiness.com.conf` instead.
- Only `reload` Nginx after `nginx -t` says *successful*, so Care/POS are never affected.

Test from your Mac 🖥️ before touching DNS:

```bash
curl -sI --resolve tezibusiness.com:80:YOUR_VPS_IP http://tezibusiness.com/ | head -n 3   # 200 OK
```

## 12. DNS 🌍

The domain currently points to the old shared hosting.

1. **A day before** (or at least an hour before): lower the TTL of the `tezibusiness.com` and
   `www` records to **300** seconds.
2. Change the records:

   | Type | Name | Value |
   | --- | --- | --- |
   | `A` | `@` | `YOUR_VPS_IP` |
   | `A` | `www` | `YOUR_VPS_IP` |

   - Delete any `AAAA` records for `@` and `www` that point to the old host (unless you are adding the VPS's own IPv6).
   - **Do not change `MX` or `TXT` records**: your email may still run on the old hosting.
   - If there is a `CAA` record, make sure it allows `letsencrypt.org`.
3. Wait until both names show the new IP (usually a few minutes) 🖥️:

   ```bash
   dig +short tezibusiness.com @1.1.1.1
   dig +short www.tezibusiness.com @8.8.8.8
   ```

## 13. SSL certificate and final Nginx site 🐧

Do this right after DNS shows the new IP (until then, HTTPS visitors reaching the VPS get an error).

```bash
sudo apt-get install -y certbot python3-certbot-nginx      # skip if certbot is already installed
sudo certbot certonly --nginx -d tezibusiness.com -d www.tezibusiness.com
```

Then switch to the final HTTPS site:

```bash
sudo cp /var/www/tezibusiness/deploy/nginx/tezibusiness.com.conf /etc/nginx/sites-available/tezibusiness.com
sudo sed -i '/\[::\]/d' /etc/nginx/sites-available/tezibusiness.com   # ONLY if step 11 needed it (no IPv6)
sudo nginx -t && sudo systemctl reload nginx
sudo certbot renew --dry-run                                         # checks auto-renewal works
```

## 14. Final checks 🖥️

```bash
curl -sI http://tezibusiness.com/       | grep -iE '^(HTTP|location)'   # 301 -> https://tezibusiness.com/
curl -sI http://www.tezibusiness.com/   | grep -iE '^(HTTP|location)'   # 301 -> https://tezibusiness.com/
curl -sI https://www.tezibusiness.com/  | grep -iE '^(HTTP|location)'   # 301 -> https://tezibusiness.com/
curl -sI https://tezibusiness.com/      | grep -iE '^(HTTP|strict)'     # 200 + strict-transport-security
```

Open https://tezibusiness.com in a browser and hard-refresh. Keep the old shared hosting for a
day or two, then cancel or clean it up (but keep its email if you use it).

## 15. Everyday use

**Deploying:** open a pull request → checks run → merge into `main` → it deploys automatically.
You do not need to log in to the server.

**Redeploy without a code change:** GitHub → **Actions → CI/CD → Run workflow** (branch `main`).

**If a new version fails its health check**, the deploy script automatically switches back to the
previous version and the GitHub job shows as failed. The site stays up.

**Roll back a version that works but is wrong:**

- Best: on GitHub, use **Revert** on the merged pull request and merge the revert. It deploys automatically.
- Fastest (on the server 🐧, takes seconds):
  ```bash
  sudo -iu tezideploy
  cd /var/www/tezibusiness
  ./deploy.sh --status                  # lists images like tezibusiness-web:1a2b3c4d5e6f
  TEZI_IMAGE_TAG=1a2b3c4d5e6f docker compose up -d --no-deps --no-build web
  docker ps --filter name=tezibusiness-web   # wait for "(healthy)"
  ```
  The next merge into `main` deploys `main` again, so also revert on GitHub.

**Logs and status** 🐧:

```bash
docker ps --filter name=tezibusiness-web
docker logs --tail 100 tezibusiness-web
sudo -iu tezideploy /var/www/tezibusiness/deploy.sh --status
sudo tail -n 50 /var/log/nginx/tezibusiness.error.log
```

**Common errors in the GitHub deploy log:**

| Message | Fix |
| --- | --- |
| `Host key verification failed` | `VPS_SSH_KNOWN_HOSTS` is wrong or the server's key changed. Redo step 6 (compare fingerprints!). |
| `Permission denied (publickey)` | Check step 5 (the key line and the 700/600 permissions), `VPS_USER`, and `AllowUsers`. |
| `rejected SSH command` | `VPS_DEPLOY_PATH` and the path in `authorized_keys` do not match. |
| `cannot talk to the Docker daemon` | `sudo usermod -aG docker tezideploy` (step 2). |
| `working tree ... has local changes` | Someone edited files in `/var/www/tezibusiness`. See them with `sudo -iu tezideploy git -C /var/www/tezibusiness status`, then undo them. |
| `port is already allocated` | Port 9007 is taken: use another port (steps 1 and 3) and update the Nginx site. |
| Build fails downloading `node` / `nginx` images | Docker Hub limit or outage: retry later, or on the server run `sudo -iu tezideploy env TEZI_BUILD_PULL=0 /var/www/tezibusiness/deploy.sh`. |
| Browser shows 502 Bad Gateway | The container is not running: `docker ps -a`, `docker logs tezibusiness-web`. |

More detail is in `DEPLOYMENT.md`.
