# Deploying floxtodon.dev with Flox

This directory runs Mastodon in production on a single Google Cloud VM, using the
same Flox tooling as local development. There's no Docker, no nginx package and no
`apt-get install` of Ruby, Node or PostgreSQL. The VM gets Flox, and Flox provides
everything else.

```
deploy/
├── ops/            Flox environment for the operator's laptop (gcloud CLI)
├── server/         Flox environment that runs in production
│   ├── .flox/      postgres, redis, puma, sidekiq, streaming, caddy as Flox services
│   ├── Caddyfile   HTTPS (automatic Let's Encrypt) + routing, replaces dist/nginx.conf
│   └── floxtodon.service   systemd unit: one `flox activate --start-services`
├── provision.sh    one-time VM setup: swap, Flox, app user, checkout, systemd
├── configure.sh    one-time: writes .env.production with secrets generated on the VM
├── deploy.sh       every deploy: pull, build assets, restart
└── upgrade-postgres.sh   one-time: PostgreSQL 14 → 17 by dump and restore
```

## How it runs

```
systemd ─▶ flox activate -d deploy/server --start-services
              ├── postgres   (unix socket, peer auth, data in /var/lib/floxtodon)
              ├── redis      (127.0.0.1, append-only file in /var/lib/floxtodon)
              ├── web        (rails db:prepare, then puma on 127.0.0.1:3000)
              ├── sidekiq    (5 threads)
              ├── streaming  (127.0.0.1:4000)
              └── caddy      (:80/:443 → streaming / static files / puma)
```

The production environment pins the same Ruby 4.0.10, Node 24.22.2 and PostgreSQL 17 as development.
Persistent state lives in `/var/lib/floxtodon`, outside the checkout. Secrets live in
`.env.production` (mode 600, git-ignored), which is generated on the server.

## GCP resources (project `floxtodon`, region `us-west1`)

| Resource       | Name                                                                        |
| -------------- | --------------------------------------------------------------------------- |
| VM             | `floxtodon`: e2-small, Debian 12, us-west1-c, 4 GB swap                     |
| Static IP      | `floxtodon-ip`                                                              |
| Cloud DNS zone | `floxtodon-dev` (the registrar, Porkbun, delegates to Google's nameservers) |
| Firewall       | `allow-http-https`: tcp 80/443 to instances tagged `web`                    |
| Media bucket   | `floxtodon-media`, uniform access, served through GCS's S3-compatible API   |

## First-time setup

Run these from the repo root on the operator's machine. `deploy/ops` provides `gcloud`.

```sh
flox activate -d deploy/ops
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo bash -s' < deploy/provision.sh
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo -u mastodon bash /home/mastodon/live/deploy/configure.sh'
```

Then fill in the values that only you should hold, directly on the server:

```sh
gcloud compute ssh floxtodon --zone us-west1-c
sudo -u mastodon nano /home/mastodon/live/.env.production   # SMTP_LOGIN, SMTP_PASSWORD (Mailjet)
```

Build the assets and start everything:

```sh
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo bash /home/mastodon/live/deploy/deploy.sh'
```

Create your admin account. The generated password is printed only to your terminal:

```sh
gcloud compute ssh floxtodon --zone us-west1-c -- \
  "sudo -u mastodon bash -c 'cd ~/live && flox activate -d deploy/server -c \"bin/tootctl accounts create USERNAME --email YOU@example.com --confirmed --approve --role Owner\"'"
```

## Day to day

```sh
# deploy the latest main
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo bash /home/mastodon/live/deploy/deploy.sh'

# service status and logs
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo -u mastodon flox services status -d /home/mastodon/live/deploy/server'
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo -u mastodon flox services logs -d /home/mastodon/live/deploy/server --follow web'
```

## Upgrading PostgreSQL

PostgreSQL 14 reached end of life in November 2026, so the environment moved to 17. A
cluster's data directory only works with the major version that created it, so the
move is a dump and restore. `upgrade-postgres.sh` does it in one pass, and you run it
**instead of** `deploy.sh` for the deploy that brings in PostgreSQL 17:

1. Stops floxtodon and starts PostgreSQL 14 on its own.
2. Dumps `mastodon_production` to `/var/lib/floxtodon/backups/` and records row counts.
3. Moves the 14 data directory aside to `/var/lib/floxtodon/postgres-14-<timestamp>`, then pulls.
4. Starts PostgreSQL 17 (the activation hook runs `initdb`), restores, runs `ANALYZE`, and
   checks the row counts match.
5. Runs `deploy.sh`, which installs dependencies, builds assets and restarts everything.

If anything fails before step 3, it restarts the site on PostgreSQL 14 untouched. The
server's checkout doesn't have the script until it pulls, so copy it from `origin/main`
and run it detached:

```sh
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo -u mastodon git -C /home/mastodon/live fetch -q &&
  sudo -u mastodon git -C /home/mastodon/live show origin/main:deploy/upgrade-postgres.sh | sudo tee /root/upgrade-postgres.sh >/dev/null &&
  sudo bash -c "nohup bash /root/upgrade-postgres.sh > /root/upgrade-postgres.log 2>&1 &"'
gcloud compute ssh floxtodon --zone us-west1-c -- 'sudo tail -f /root/upgrade-postgres.log'
```

**Rolling back** after step 3: stop floxtodon, move `/var/lib/floxtodon/postgres` aside,
move the `postgres-14-<timestamp>` directory back to `postgres`, check out the previous
commit (or revert the change on `main`), and run `deploy.sh`. Once the site has run well
on 17 for a while, delete the old cluster and the dump.

## Sizing

An e2-small has 2 GB RAM. The environment runs one Puma worker (`WEB_CONCURRENCY=1`)
and five Sidekiq threads, and `provision.sh` adds 4 GB of swap for asset builds. To
grow, stop the VM, change its machine type, then start it again. The disk, IP and data
are unaffected.

## Updating package versions

Flox needs a FloxHub login (`flox auth login`) to resolve packages, and the server
isn't logged in. So change versions on your own machine and commit the result: edit
`deploy/server/.flox/env/manifest.toml`, then run `flox list -d deploy/server` to
re-resolve `manifest.lock` (this works from a Mac even though the environment is
Linux-only), and commit both files. The server only builds from the committed lock,
which needs no login.
