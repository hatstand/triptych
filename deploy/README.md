# Deploying to marvin

Every push to `main` runs `.github/workflows/deploy.yml`:

1. **image**: builds the Dockerfile and pushes `ghcr.io/hatstand/triptych:<sha>` (and `:main`)
   using the job's own `GITHUB_TOKEN`.
2. **deploy**: joins the tailnet as an ephemeral `tag:ci` node through Tailscale **workload
   identity federation** (GitHub's OIDC token is exchanged for a short-lived Tailscale credential,
   so nothing secret is stored in GitHub), then runs `tailscale ssh deploy@marvin <sha>`.
   On marvin, the `deploy` user's login shell is [`triptych-deploy`](triptych-deploy). It checks
   out that commit, pulls the image, recreates everything but `web`, then rolls `web` over to
   the new image without a gap ([below](#zero-downtime-web)).

No long-lived credential exists anywhere. The repo and the GHCR package are public, so marvin
needs no registry login. The Tailscale client ID and audience aren't secrets either.

## One-time setup

### Tailscale (admin console)

Tailscale SSH only allows a tagged source (the CI runner) to reach a **tagged** destination, so
marvin has to become `tag:marvin`. Tagged devices aren't `autogroup:member`, so they also need
their own Funnel attribute and any access rules you rely on for your own devices.

Add to the tailnet policy file:

```jsonc
"tagOwners": {
  "tag:ci":     ["autogroup:admin"],
  "tag:marvin": ["autogroup:admin"],
},
"grants": [
  // CI may reach only marvin's SSH port.
  {"src": ["tag:ci"], "dst": ["tag:marvin"], "ip": ["22"]},
  // Keep your own access to marvin (skip if you still allow everything).
  {"src": ["autogroup:member"], "dst": ["tag:marvin"], "ip": ["*"]},
],
"ssh": [
  // metabeer-deploy and edge-deploy belong to Metabeer and hatstand/marvin-edge.
  {"action": "accept", "src": ["tag:ci"], "dst": ["tag:marvin"], "users": ["deploy", "metabeer-deploy", "edge-deploy"]},
  // autogroup:self no longer covers marvin once it's tagged.
  {"action": "check", "src": ["autogroup:member"], "dst": ["tag:marvin"], "users": ["autogroup:nonroot", "root"]},
],
"nodeAttrs": [
  // Funnel for /inbound keeps working once marvin is tagged.
  {"target": ["tag:marvin"], "attr": ["funnel"]},
],
// Checked on every policy save: CI gets SSH as deploy and nothing else on marvin.
"tests": [
  {"src": "tag:ci", "accept": ["tag:marvin:22"],
   "deny": ["tag:marvin:8000", "tag:marvin:9070", "tag:marvin:11434"]},
],
"sshTests": [
  {"src": "tag:ci", "dst": ["tag:marvin"], "accept": ["deploy", "metabeer-deploy", "edge-deploy"], "deny": ["root"]},
],
```

Then:

1. Tag marvin: Machines → marvin → **Edit ACL tags** → `tag:marvin`.
2. Trust credentials → **Credential** → **OpenID Connect** → issuer **GitHub**.
   Subject: `repo:hatstand@314491/triptych@1430922288:environment:marvin`. This repo's tokens
   carry the owner and repo IDs; if it doesn't match, Tailscale shows the subject it received.
   Scope: **Auth Keys (write)** with tag `tag:ci`. Copy the **Client ID** and **Audience**.

### GitHub (repo settings)

1. Environments → **New environment** `marvin` → Deployment branches: **Selected branches** → `main`.
2. In that environment, add **variables** (not secrets) `TS_OAUTH_CLIENT_ID` and `TS_AUDIENCE`.
3. After the first image build, set the `triptych` package to **Public** (Packages → triptych →
   Package settings) so marvin can pull without logging in.

### marvin

```bash
sudo tailscale set --ssh
sudo install -m 0755 deploy/triptych-deploy /usr/local/bin/triptych-deploy
echo /usr/local/bin/triptych-deploy | sudo tee -a /etc/shells
sudo useradd --system --create-home --shell /usr/local/bin/triptych-deploy --groups docker deploy
# docker-rollout, as a Docker CLI plugin for every user (pinned; check the release notes to upgrade)
# (not curl --create-dirs: its 0750 directories hide every CLI plugin, compose too, from non-root)
sudo install -d -m 0755 /usr/local/lib/docker/cli-plugins
sudo curl -fsSL https://raw.githubusercontent.com/wowu/docker-rollout/v0.14/docker-rollout \
  -o /usr/local/lib/docker/cli-plugins/docker-rollout
sudo chmod 0755 /usr/local/lib/docker/cli-plugins/docker-rollout
sudo -u deploy docker rollout --version     # docker-rollout version v0.14
sudo git clone https://github.com/hatstand/triptych /srv/triptych
sudo cp .env /srv/triptych/.env            # your current .env, with COMPOSE_FILE set
sudo chown -R deploy: /srv/triptych
```

The compose project is named `triptych` regardless of directory, so the Restate and Ollama volumes
carry over from wherever you run it today. Stop any Tilt session first, since it uses the same
project name.

**Check that `docker stop` can signal containers.** Docker loads its own `docker-default` AppArmor
profile only when none is loaded, so a stale `/etc/apparmor.d/docker` left by an old package wins at
every boot. marvin had one from 2019, older than the rule letting runc signal containers, so every
stop waited out the 10s timeout and Docker killed the container: the old `web` kept serving until
it died mid-request (journal: `runc ... unable to signal init: permission denied`; audit:
`profile="docker-default" ... peer="runc"`). Move it aside and let Docker load its own:

```bash
sudo mv /etc/apparmor.d/docker /root/apparmor.d-docker.old
sudo apparmor_parser -R /root/apparmor.d-docker.old && sudo systemctl restart docker
# check: well under a second, not 10 (the sleep lets Python install its handler first)
docker run -d --name sigtest python:3.14-slim python -c \
  "import signal,time; signal.signal(signal.SIGTERM, lambda *a: exit(0)); time.sleep(300)"
sleep 3; time docker stop sigtest; docker rm sigtest
```

Membership in the `docker` group is effectively root on marvin. The restricted login shell and the
`environment: marvin` trust subject are what keep that down to "deploy a commit from main".

### First sign-in

The UI only accepts passkeys, and the first one needs an invite. On marvin:

```bash
cd /srv/triptych && sudo -u deploy docker compose exec web python -m triptych.invite you@example.com
```

Open the printed link (it uses `PUBLIC_BASE_URL`, which must be the address you browse to, e.g.
`https://triptych.axolotl-goblin.ts.net`), send the prefilled email from that address to prove it
(the Email Worker must be set up), and create a passkey. Add a second one from the account
page so a lost device doesn't lock you out; if it does, issue yourself another invite.
Once the admin pages below are set up, the **Invites** form there does the same from a browser.

To let people sign up themselves, set `SIGNUPS=waitlist` in `/srv/triptych/.env` and redeploy; their
accounts then wait on the admin page's **Waitlist** card until you let them in.

### Restate UI

The Restate admin API + UI stays on marvin's loopback unless you set `RESTATE_ADMIN_BIND` in
`/srv/triptych/.env` to marvin's Tailscale IP (`tailscale ip -4`). Then it's at
`http://marvin:9070` from the tailnet, while Postgres, ingress, web and smtp stay on loopback. It
has no auth of its own, so the tailnet policy is what guards it (the `tag:ci` test above already
denies CI access to 9070).

If the docker service can start before tailscaled has the address, the bind fails and the
restate container doesn't come up. Allow binding addresses that aren't up yet:

```bash
echo 'net.ipv4.ip_nonlocal_bind = 1' | sudo tee /etc/sysctl.d/99-triptych.conf && sudo sysctl --system
```

Without `RESTATE_ADMIN_BIND`, tunnel instead: `ssh -L 9070:127.0.0.1:9070 marvin`.

## Admin pages

`https://triptych.axolotl-goblin.ts.net/admin` shows ingest status across every user and whether
the LLM is up. There is no app login: who you are comes from Tailscale.

`tailscale serve` deletes any `Tailscale-User-*` headers a client sends and, for requests from a
user-owned tailnet device, sets `Tailscale-User-Login` to that user's login. Tagged devices and
Funnel traffic get no identity header. This works the same for a Tailscale Service as for a
machine's own name; what matters is the device the request comes from, not that marvin is tagged.
The admin app accepts a request only if that login is listed in `ADMIN_TAILSCALE_LOGINS`.

The header is only trustworthy if Serve is the only way in, so the admin app (`compose` service
`admin`) listens on a Unix socket and nothing else. Funnel (`/inbound`), the compose network, and
any future public route all reach the web app on port 8000, which ignores these headers. Never
point a proxy at the admin socket. Because Serve vouches for any request from your device,
including a form another site's tab posts, the invite form also requires a matching `Origin`
(`ADMIN_ORIGINS`, defaulting to `PUBLIC_BASE_URL`'s).

One-time setup on marvin (needs a Tailscale release whose `tailscale serve --help` lists
`unix:` targets):

```bash
sudo install -d -o 10001 -g 10001 -m 0700 /srv/triptych/run    # the image's `app` user
sudo tee -a /srv/triptych/.env <<'ENV'
COMPOSE_PROFILES=admin
ADMIN_TAILSCALE_LOGINS=john.maguire@gmail.com
ENV
sudo tailscale serve --service=svc:triptych --https=443 --set-path=/admin unix:/srv/triptych/run/admin.sock
```

The next deploy starts the `admin` service. The socket's directory is mode 0700, so only root
(which includes tailscaled) and the container can connect to it. `ADMIN_TAILSCALE_LOGINS` is a
comma-separated list; leaving it empty locks everyone out.

To link the Restate UI from the admin page, set `RESTATE_UI_URL` in `.env` to where a browser
reaches it: `https://marvin.axolotl-goblin.ts.net:9070` if you serve it with
`tailscale serve --bg --https=9070 127.0.0.1:9070`, or `http://marvin:9070` with `RESTATE_ADMIN_BIND`.

## Public access

`https://triptych.purplehatstands.com` is served from marvin itself. The home router forwards 80
and 443 to marvin, where `compose/direct.yaml` publishes `proxy` (Caddy) on marvin's LAN address.
Caddy gets a Let's Encrypt certificate for `PUBLIC_HOST` (TLS-ALPN on 443; 80 only redirects
`http://`), keeps it in the `caddy-data` volume and renews it itself. On 443 Caddy trusts no
forwarded headers and sets `X-Forwarded-For` to the connection's address, which is what the rate
limits key on. The DNS record is DNS only (grey cloud), so Cloudflare doesn't see the traffic.

What the internet can reach is the web app: sign-in, invite links, the UI, calendar feeds and
`/inbound`. It can't reach `/admin` (a Unix socket behind `tailscale serve`; the web app has no
such route), the Restate UI (loopback, served on the tailnet by `tailscale serve --https=9070`),
Postgres, Ollama or SMTP (`compose/public.yaml` unpublishes them). Sign-in, registration and the
invite page are rate limited per client address, adding plans and asking questions per user
(`src/triptych/web/ratelimit.py`). Accounts still only come from invites.

Passkeys are tied to their RP ID, so the ones made on `triptych.axolotl-goblin.ts.net` don't work
on the public name; everyone re-registers from an invite after the switch. The ts.net name keeps
serving `/admin` (and the `/static` it uses), but signing in there stops working. Calendar feed
URLs change too (new host and `SECRET_KEY`), so re-subscribe.

### One-time setup

1. **Secret key.** In `/srv/triptych/.env`, set `SECRET_KEY` to a new random value
   (`python3 -c 'import secrets; print(secrets.token_urlsafe(32))'`). The repo is public, so the
   default is too, and it signs calendar feed URLs and passkey ceremony state.
   `compose/public.yaml` refuses to start without it. (The Postgres password can stay: the overlay
   unpublishes its port, so only compose neighbours, which hold `DATABASE_URL` anyway, reach it.)

2. **Router**: forward TCP 443 and 80 to marvin's LAN address (give marvin a DHCP reservation so
   it keeps it). The router's WAN address must be the public one (`curl -4 ifconfig.me` on
   marvin); the ISP gateway has to be in bridge mode, since it drops inbound 443 otherwise.

3. **Switch over**: add to `/srv/triptych/.env` (keep the other lines):

   ```bash
   COMPOSE_FILE=compose.yaml:compose/ollama.yaml:compose/gpu-rocm.yaml:compose/public.yaml:compose/direct.yaml
   PUBLIC_BASE_URL=https://triptych.purplehatstands.com
   PUBLIC_HOST=triptych.purplehatstands.com
   PUBLIC_BIND=<marvin's LAN address>
   WEBAUTHN_RP_ID=purplehatstands.com
   ADMIN_ORIGINS=https://triptych.axolotl-goblin.ts.net
   ```

   `compose/public.yaml` needs Docker Compose 2.24.4 or later (`docker compose version`). Then
   redeploy (re-run the **Deploy** workflow, or `tailscale ssh deploy@marvin <sha>`).

4. **DNS** (Cloudflare → purplehatstands.com → DNS): point `triptych` at the public address,
   **DNS only** (grey cloud): an `A` record, or a CNAME to another DNS-only name for marvin. Mail
   at `@triptych.purplehatstands.com` isn't possible alongside a CNAME; use the apex for mail. If
   Caddy tried for the certificate before DNS pointed here, `docker compose restart proxy` makes
   it ask again straight away; `docker compose logs -f proxy` shows "certificate obtained
   successfully".

5. **Check**, from outside the house (phone on mobile data): `https://triptych.purplehatstands.com/login`
   loads, and `curl -sI https://triptych.purplehatstands.com/login | grep -i strict` shows the
   app's HSTS header. Send a plan by email to check the Email Worker reaches `/inbound`. The
   access lines in `docker compose logs web` should show visitors' public addresses, not 172.x
   (that would mean every visitor shares one rate limit).

6. **Passkeys**: open `https://triptych.axolotl-goblin.ts.net/admin`, create an invite for
   yourself (the link now points at the public host), and register a passkey from it; it's added
   to your existing account. Delete the old ts.net passkeys from the account page afterwards.

Once the Email Worker posts to `https://triptych.purplehatstands.com/inbound`, turn Funnel off
(`tailscale funnel status` to see what's on). Keep the ts.net `tailscale serve` for `/`, though:
the admin pages load their CSS and scripts from it.

To go back to tailnet-only, remove `:compose/public.yaml:compose/direct.yaml` and the lines above
from `.env` and redeploy. Passkeys registered on the public name then stop working on the ts.net
name instead.

### Behind the shared edge

marvin also serves other sites (Metabeer), so 80 and 443 belong to a separate Caddy stack,
[hatstand/marvin-edge](https://github.com/hatstand/marvin-edge), deployed from its own repo.
`compose/edge.yaml` replaces `compose/direct.yaml`: `proxy` stops publishing 80/443 and joins the
edge's `edge` network as `triptych-proxy`, and the edge's `triptych.purplehatstands.com` block
sends everything to `triptych-proxy:8000`. `proxy` keeps loopback `:8000` for `tailscale serve`,
and docker-rollout works as before.

To switch (a few seconds without the public site, between steps 3 and 4):

1. Bring up the edge stack's containers without starting them, so its network and volume exist:
   `cd /srv/edge && sudo -u edge-deploy docker compose create`.
2. Copy the certificate and ACME account across, so the edge doesn't order a new one:
   `docker run --rm -v triptych_caddy-data:/from:ro -v edge-caddy-data:/to alpine cp -a /from/. /to/`.
3. In `/srv/triptych/.env`, change `:compose/direct.yaml` to `:compose/edge.yaml` at the end of
   `COMPOSE_FILE` and remove `PUBLIC_BIND`, then redeploy (`tailscale ssh deploy@marvin <sha>`).
4. Start the edge: `cd /srv/edge && sudo -u edge-deploy docker compose up -d`.
5. Check as in step 5 above: the site loads from mobile data, and `docker compose logs web` shows
   visitors' public addresses.

To go back, reverse step 3 after stopping the edge (`docker compose down` in `/srv/edge`).

## Keeping originals (R2)

Every email, upload and paste is kept, encrypted with per-user keys, in a private R2 bucket so it
can be reprocessed later (src/triptych/inputs.py). Until `INPUTS_BUCKET` is set, nothing is kept.

1. Cloudflare dashboard → R2 → create bucket `triptych-inputs` (no public access).
2. R2 → Manage API tokens → create a token with **Object Read & Write** on that bucket only.
3. Make a master keyset: `uv run python -m triptych.inputs new-master-keyset`. Put a copy in your
   password manager first: losing it loses every original.
4. Add to `/srv/triptych/.env` and redeploy:

   ```
   INPUTS_BUCKET=triptych-inputs
   INPUTS_ENDPOINT_URL=https://<account id>.r2.cloudflarestorage.com
   INPUTS_ACCESS_KEY_ID=<token's access key id>
   INPUTS_SECRET_ACCESS_KEY=<token's secret access key>
   INPUTS_MASTER_KEYSET='<the JSON from step 3>'
   ```

### Reprocessing

/admin → Reprocess does finished ingests again (src/triptych/services/reprocess.py), either by
extracting the kept original with a model you name, or by re-deriving from the output already
stored (no GPU, for after a change to `enrich` or grouping). Start with a dry run, read the diff,
then press **Apply** on that batch: it re-derives from the runs the dry run recorded, so nothing is
extracted twice. Applying updates matching reservations in place, files new ones, and never deletes
anything or brings back what someone deleted. Ingests from before originals were kept can only be
re-derived.

To try a candidate model on real mail, `ollama pull` it and set `SHADOW_MODEL=<model>` in `.env`:
every new ingest is then also extracted with it, and the diff shows up on /admin as batch `shadow`,
never applied.

### Worked examples

When someone corrects a reservation on the trip page, the email and the answer they wanted are kept
as an example for their account (src/triptych/examples.py). With `LLM_EXAMPLES=1` in `.env`, up to
three of a user's own examples are shown to the model before each new document of theirs: the same
sender's first, then any that read much the same. "Much the same" is decided by `EMBED_MODEL`
(embeddinggemma, ~0.6 GB, pulled by `ollama-pull` and kept loaded next to `LLM_MODEL`), and by
shared words if Ollama can't embed. Each run records the examples it was shown
(`extraction_run.examples`). Leave it off until the evals show it helps.

### Eval set sharing

Accounts can opt in on the account page (Eval set) to share their originals with the extraction eval
set (src/triptych/evalset.py). Opting in copies, decrypted, every original they already have to a
second private bucket, and every new ingest is copied as it finishes, failed and no-travel ones
included. Each ingest becomes `inputs/<ingest id>/` holding `original.<ext>`, `parsed.txt` and
`case.json` (its run's output, the draft to label). Until `EVALS_BUCKET` is set, the tab isn't shown.

1. R2 → create bucket `triptych-evals` (no public access).
2. Give the `triptych-inputs` token **Object Read & Write** on `triptych-evals` too: copies go
   through the same client.
3. Add `EVALS_BUCKET=triptych-evals` to `/srv/triptych/.env` and redeploy.

Stopping sharing stops new copies; copies already made stay.

<a id="zero-downtime-web"></a>
## Zero-downtime deploys

`web` has no host port. `proxy` (Caddy, in `compose.yaml`) owns loopback `:8000` (and, with
`compose/direct.yaml`, the public 80 and 443), and passes every request to `triptych-web:8000`, web's
alias, which resolves to every running `web` container. (Not plain `web`: on marvin's shared
`edge` network that name also resolves to other stacks' `web`.) The deploy script runs
[docker-rollout](https://github.com/wowu/docker-rollout): it starts a second `web` on the new
image, waits for its healthcheck (`GET /livez`), then stops the old one. For those seconds both
serve. Uvicorn stops accepting before it exits (and cuts live-update streams after 2s, which
browsers reopen), so Caddy's next dial reaches the new container. If no `web` answers at all,
Caddy holds the request and retries for up to 30s instead of returning 502. If the new container
never gets healthy, the rollout removes it and fails the deploy, and the old one keeps serving.

The rest is recreated as before. The worker is down for a few seconds, but Restate keeps
accepting invocations and retries them until it's back. `admin` (the ts.net `/admin`) and `smtp`
blink too.

**Migrations must be backward-compatible**, because the old `web` runs against the new schema
until the new one is healthy: add columns and tables freely, but rename or drop only in a later
deploy, once no running code uses them. `scripts/lint_migrations.py` (squawk) catches the usual
locking and breaking changes.

### Switching an existing marvin over (once)

1. Install docker-rollout as in [marvin](#marvin) above, and reinstall the deploy script, since
   the `deploy` login shell is a copy, not the checkout:
   `sudo install -m 0755 /srv/triptych/deploy/triptych-deploy /usr/local/bin/triptych-deploy`.
   The new script refuses to run without docker-rollout, before touching anything. Repeat the
   `install` whenever `deploy/triptych-deploy` changes.
2. Merge. That deploy can't avoid one short gap: the old `web` holds `:8000` until it's replaced,
   so `proxy` starts a second or so after it. Every deploy after that has none.

`tailscale serve` needs no change: `svc:triptych` still points at `127.0.0.1:8000`, now `proxy`,
so the ts.net `/admin` page's `/static` and Funnel's `/inbound` keep working.

### Moving the passkey RP ID

Production's RP ID has been the apex, `purplehatstands.com`. To bind passkeys to
`triptych.purplehatstands.com` instead without locking anyone out:

1. **AASA on the new host.** iOS only lets the app use passkeys for an RP ID whose
   `/.well-known/apple-app-site-association` lists it. Add to `/srv/triptych/.env` and redeploy:

   ```bash
   APPLE_APP_IDS=7B2GP77Y4A.com.davidsansome.triptych
   ```

   Check `curl -i https://triptych.purplehatstands.com/.well-known/apple-app-site-association`
   returns the app ID, then (after a while) Apple's copy at
   `https://app-site-association.cdn-apple.com/a/v1/triptych.purplehatstands.com`.
2. **App build.** Ship an iOS build whose entitlements name both domains
   (`webcredentials:triptych.purplehatstands.com` and `webcredentials:purplehatstands.com`).
   Builds without it can't sign in once the RP ID moves.
3. **Switch.** Add to `/srv/triptych/.env` and redeploy:

   ```bash
   WEBAUTHN_RP_ID=triptych.purplehatstands.com
   WEBAUTHN_LEGACY_RP_IDS=purplehatstands.com
   ```

The app has no "older passkey" button, but its passkeys are the same iCloud Keychain ones Safari
sees: sign in once on the website with the older one, add a new passkey there, and the app picks
it up. New passkeys are made for the new RP ID. A passkey for the old one still signs in,
from the login page's "Use a passkey for purplehatstands.com" button, and lands on the account
page, which marks it **older** and asks for a new passkey. Each passkey's RP ID is recorded on
its next sign-in (`passkey.rp_id`), so you can see who hasn't moved yet:

```bash
docker compose exec postgres psql -U triptych -c \
  "SELECT e.email, p.name, p.rp_id, p.last_used_at FROM passkey p
   JOIN user_email e USING (user_id) WHERE p.rp_id IS DISTINCT FROM 'triptych.purplehatstands.com'"
```

Once that's empty (or the stragglers have invites), remove `WEBAUTHN_LEGACY_RP_IDS` and redeploy:
older passkeys then stop working and the second button goes away. The apex AASA Worker below
(and `webcredentials:purplehatstands.com` in the app) can go then too.

## Manual deploy / rollback

Run the **Deploy** workflow from the Actions tab, or from a tailnet device that can SSH as
`deploy`: `tailscale ssh deploy@marvin <sha>`. Any commit on `main` that has an image works.

Each deploy also tags the image it deployed as `triptych-app`, the image compose falls back to when
`TRIPTYCH_IMAGE` isn't set. So a `docker compose up` run by hand in /srv/triptych (after editing
`.env`, say) recreates containers on the deployed code, not on an old local build.

## iOS Passkeys & Apex AASA (`purplehatstands.com`)

Until the RP ID moves (above), production sets `WEBAUTHN_RP_ID=purplehatstands.com`, so iOS checks
`https://purplehatstands.com/.well-known/apple-app-site-association` (not `triptych.purplehatstands.com`)
before allowing native Passkeys for `7B2GP77Y4A.com.davidsansome.triptych`. Because the Triptych
container serves `triptych.purplehatstands.com` only, the apex AASA file is served by the
Cloudflare Worker in `cloudflare/aasa-worker/`.

### One-time setup

1. **Proxied apex DNS record** (Cloudflare → `purplehatstands.com` → DNS):
   Cloudflare Workers routes only fire on proxied (orange cloud) hostnames. If the apex has no HTTP
   origin yet, add a **Proxied** `AAAA` record for `@` (`purplehatstands.com`) pointing to `100::`
   (discard prefix — standard Cloudflare Workers dummy origin; `MX` records for mail stay untouched).
2. **Deploy the AASA Worker**:
   ```bash
   cd cloudflare/aasa-worker
   npm install
   npm run deploy
   ```
   This binds the worker to `purplehatstands.com/.well-known/apple-app-site-association` and returns
   `{"webcredentials":{"apps":["7B2GP77Y4A.com.davidsansome.triptych"]}}` with
   `Content-Type: application/json` and `Cache-Control: public, max-age=3600`.
3. **Verify** both the apex and Apple's AASA CDN:
   ```bash
   curl -i https://purplehatstands.com/.well-known/apple-app-site-association
   curl -i https://app-site-association.cdn-apple.com/a/v1/purplehatstands.com
   ```
   Debug builds of the iOS app use `webcredentials:purplehatstands.com?mode=developer` so they fetch
   directly from the apex without waiting for Apple's CDN cache.

For self-hosted deployments where `WEBAUTHN_RP_ID` equals the UI host itself, set
`APPLE_APP_IDS=7B2GP77Y4A.com.davidsansome.triptych` (comma-separated `<TeamID>.<BundleID>`) in
`.env`; FastAPI then serves `GET /.well-known/apple-app-site-association` directly.
