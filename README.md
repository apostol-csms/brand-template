# Apostol CSMS — brand-template

Template repository for deploying a new Apostol CSMS brand. One command creates a brand-specific repo pre-wired with `install.sh`, `update.sh`, `check.sh`, a multi-env structure, and the reference `docker-compose.yaml`.

```
Platform side              │  Brand side (your deployment)
───────────────────────────┼─────────────────────────────────────────
apostol-csms/backend       │  <brand>/csms          ← this template
apostol-csms/db            │  ├── docker-compose.yaml
apostol-csms/frontend      │  ├── .env.template
apostol-csms/cs            │  ├── install.sh / update.sh / check.sh
↓                          │  ├── envs/{dev,stage,prod}/
ghcr.io/apostol-csms/      │  │   ├── platform.lock.json
  ├── csms-backend (public)│  │   └── secrets/load-from-vault.sh
  └── csms-ocpp    (public)│  └── hooks/{pre,post}-{install,update}.sh
```

**Philosophy:** platform publishes public Docker images and private source repos. Brand owns the deployment — `docker-compose.yaml`, secrets, hooks, version pinning — and never automatically rebuilds when platform ships a new version.

## Quick start

The condensed path. For a first brand, or when something needs to be
right the first time, read **"Standing up a new brand — full
walkthrough"** below instead: it covers the steps that have to happen
*before* `install.sh` and the order they go in.

```bash
# 1. Create a brand repo from this template (GitHub CLI).
gh repo create <brand>/csms --template apostol-csms/brand-template --private --clone
cd csms

# 2. Edit the per-env overrides. Replace example.com with your domain.
$EDITOR envs/prod/.env.template
$EDITOR envs/prod/platform.lock.json   # bump PLATFORM_VERSION + digests

# 3. Put the secrets where the loader will find them. The shipped
#    envs/<env>/secrets/load-from-vault.sh is a working multi-provider
#    dispatcher (file / env / vault / aws-sm), not a stub — for the
#    simplest case just create ../.secrets/prod.env.
$EDITOR ../.secrets/prod.env

# 4. Stage the license and issue TLS (see "TLS certificates" below —
#    ELEVEN separate certificates, not one multi-SAN).
cp <issued>.license.json ../.secrets/license.json

# 5. Deploy.
./install.sh --env=prod
./check.sh
```

### TLS certificates — eleven lineages, not one

`default.conf.template` points every `server` block at its **own**
certificate directory (`/etc/letsencrypt/live/cloud.${DOMAIN}/`,
`/live/api.${DOMAIN}/`, …). A single `certbot certonly` with a long list
of `-d` produces **one** lineage named after the first `-d`, and nginx
then fails to start on the other ten. Issue them one per name; the apex
takes `www` along with it:

```bash
D=<your-domain>; EMAIL=<a mailbox you actually read>
certbot certonly --standalone --non-interactive --agree-tos --email "$EMAIL" \
  --key-type ecdsa --cert-name "$D" -d "$D" -d "www.$D"
for s in cloud cpo cs admin driver pay auth api ws ocpp; do
  certbot certonly --standalone --non-interactive --agree-tos --email "$EMAIL" \
    --key-type ecdsa --cert-name "$s.$D" -d "$s.$D"
done
# RSA 2048 copies for the hosts stations connect to — see below
for s in ocpp ws; do
  certbot certonly --standalone --non-interactive --agree-tos --email "$EMAIL" \
    --key-type rsa --rsa-key-size 2048 --cert-name "$s.$D-rsa" -d "$s.$D"
done
cp -a /etc/letsencrypt <workspace>/.secrets/letsencrypt   # hooks/pre-install.sh picks it up
```

`--key-type ecdsa` is spelled out because certbot 1.x defaults to RSA.

**Two certificates on the stations' hosts.** OCPP-J 1.6 §6.2.1 says the server
certificate SHALL be RSA ≤ 2048 bits; OCPP 2.0.1 A00.FR.318 requires both ECDSA
and RSA cipher suites. nginx holds both pairs in the `ocpp.`/`ws.` server blocks
and serves whichever the station asks for. `tls-rsa` (run by `entrypoint.sh`)
wires in `/etc/letsencrypt/live/<host>-rsa/` when it exists and **silently falls
back to ECDSA only** when it does not — a 1.6 station without elliptic curves
then fails the handshake and never reaches the Central System's log. On a
running host, issue the copies inside the container:

```bash
for s in ocpp ws; do
  docker exec nginx certbot certonly --webroot -w /var/www/certbot --non-interactive \
    --key-type rsa --rsa-key-size 2048 --cert-name "$s.<domain>-rsa" -d "$s.<domain>"
done
docker exec nginx sh -c 'tls-rsa && nginx -t && nginx -s reload'
```

All twelve names must resolve to the host **before** certbot runs — there
is no wildcard in the shipped config, and `hooks/pre-install.sh` bakes the
tree into the nginx image at build time.

Renewal is the nginx container's job (`certbot renew --webroot`, twice a
day, with `nginx -s reload` as deploy-hook). **Disable the host's own
`certbot.timer`** — issuing above leaves it enabled, and once the stack
holds :80 a host-side standalone renewal fails silently every twelve
hours until the certificate expires.

### Pulling from a private registry

Defaults are the public contour: platform images from GHCR, base images
from Docker Hub. A brand mirroring images into its own registry sets three
variables in `envs/<env>/.env.template` — `REGISTRY`, `BASE_REGISTRY`,
`PGBOUNCER_IMAGE` (see `[R-0]` in `.env.template`) — and
puts `REGISTRY_USER` / `REGISTRY_PASS` in `.secrets/<env>.env`.
`install.sh` and `update.sh` then run `docker login` before `compose
pull`; with the variables absent the step is skipped and nothing changes.

Verify the switch before deploying — this must print `0`:

```bash
docker compose --env-file workdir/.env config | grep -cE 'ghcr\.io|docker\.io'
```

One-liner for a fresh server (clones the repo, re-execs itself):

```bash
curl -fsSL https://raw.githubusercontent.com/<brand>/csms/main/install.sh | \
  BRAND_ENV=prod \
  BRAND_REPO_URL=https://github.com/<brand>/csms \
  bash
```

## Standing up a new brand — full walkthrough

Written after doing it for real. The order matters: several steps have to
happen before `install.sh` runs, and finding that out afterwards costs a
teardown.

### 0. Decide the identity first

Four values, and they are awkward to change later:

| | |
|---|---|
| **Brand code** | lowercase, `^[a-z0-9][a-z0-9-]*$`, ≤32 chars. Becomes `PROJECT_NAME`, the compose project, the volume prefix (`<code>_postgresql`), the OAuth2 audience and the vault filename. Keep it short and distinct from other brands' codes. |
| **Display name** | what users see. Comes from the license, not from env — the frontends read it through the signed manifest. |
| **Domain** | the deploy domain. It may differ from the brand's marketing domain (a brand may be `example.com` while its deployment runs on `example.space`) — the license carries the deploy one. |
| **Database name** | `PGDATABASE`. Not the same string as the config folder `csms`; pick something short, it ends up in every connection. |

### 1. Issue the license

Nothing starts without it: `backend` refuses to boot with "License
unavailable", and `csms-db` decrypts its SQL through the license's
`csms_db_stanza`.

```bash
cd <workspace>/tools/platform-tools
$EDITOR brands/<code>.payload.json      # copy an existing one, 11 fields
./brands/reissue.sh <code> --workspace <workspace>/brands
```

- `iat` and `jti` are stamped by the issuer — never edit them by hand.
- `exp` is the one field the operator sets. A permanent brand gets
  `9999999999`; anything time-boxed (a demo, a trial, an audit stand)
  gets a real timestamp.
- `--workspace` matters: the default still points at the pre-2026-05
  layout, and without it the script silently skips staging the license.
- Validate before shipping it anywhere:

```bash
./venv/bin/python bin/csms-license-issue validate ~/csms-vault/issued/<code>.license.json \
    --pub ~/csms-vault/platform-pub.pem --cek-file ~/csms-vault/csms-db.cek
```

A release does **not** invalidate a license — the CEK is platform-stable.
Re-issue only on renewal, identity change, or limit change.

### 2. Create the repo and the workspace

```bash
gh repo create <org>/csms --template apostol-csms/brand-template --private
mkdir -p <workspace>/brands/<code> && cd $_
git clone git@github.com:<org>/csms.git
mkdir .secrets && chmod 700 .secrets
cp ~/csms-vault/issued/<code>.license.json .secrets/license.json && chmod 600 $_
```

The brand workspace (`brands/<code>/`) is **not** a git repo — the repos
live one level deeper. `.secrets/` sits beside `csms/`, never inside it.

### 3. DNS — twelve names, before anything else

There is no wildcard in the shipped nginx config. Point all of these at
the host and wait for propagation **before** issuing certificates:

```
<domain>  www  cloud  cpo  cs  admin  driver  pay  auth  api  ws  ocpp
```

`files.<domain>` is optional, a separate address of stored files (`/file/*` only).
Point the name at the host, issue its certificate (`--cert-name files.<domain>`; on a
running node with `--webroot -w /var/www/certbot` inside the `nginx` container), then
recreate `nginx`: the host is served only when the certificate is there at its start.

`ws` and `ocpp` are the two that get forgotten, and each is a separate
failure a long way downstream — websockets dead, stations unable to
connect.

### 4. Prepare the host

```bash
# Docker from the official repository (get.docker.com works too;
# hooks/bootstrap-host.sh uses it if you prefer a one-liner).
# Then, three things that are easy to skip and unpleasant to debug:

# a) log limits — /etc/docker/daemon.json often does not exist at all
{"log-driver":"json-file","log-opts":{"max-size":"50m","max-file":"3"}}

# b) time sync — the manifest envelope rejects clock skew over 300s,
#    and a fresh minimal image may have no NTP service installed
timedatectl show -p NTPSynchronized --value    # must be "yes"

# c) after issuing certificates in step 5, disable the host certbot timer
systemctl disable --now certbot.timer
```

That last one is not optional. Renewal belongs to the nginx container;
the host timer, left enabled, tries a standalone renewal every twelve
hours, finds :80 taken, and fails silently until the certificate expires.

Check RAM against the brand's profile — the stack runs on 3 GB, but
`PG_*` tuning must match the host. Never copy a PostgreSQL profile from
another brand: a 12 GB `shared_buffers` from a large server stops
PostgreSQL from starting on a small one.

### 5. TLS — see "TLS certificates" above

Issue eleven lineages plus the two RSA copies, then pull the tree into the workspace so
`hooks/pre-install.sh` can bake it into the nginx image:

```bash
scp -r root@host:/etc/letsencrypt <workspace>/brands/<code>/.secrets/letsencrypt
```

Use `tar` over ssh rather than `scp -r` if you want the `live/ →
archive/` symlinks and the 600 modes preserved — and you do.

### 6. Customise the repo

| File | What to change |
|---|---|
| `envs/<env>/.env.template` | `PROJECT_NAME`, `DOMAIN`, `PGDATABASE`, the `PROJECT_*` block, `COMPANY_*`, payment and map provider, SMTP, `WS_HOST`, `PG_*` profile |
| `envs/<env>/platform.lock.json` | `platform_version` + image digests |
| `envs/templates/backend/db/sql/.env.key.psql.template` | trim the superset to your market's provider |
| `.env.template` `[R-0]` | only if you mirror images into your own registry |
| `docker-compose.yaml` | remove services the brand does not have — `landing` if there is no marketing site, `stripe-cli` outside development |

Drop the deploy launcher next to the others: copy an existing brand launcher
(the pure registry consumer) as `brands/<brand>.sh` and set `ARC_NAME`, `SSH_HOST`, `ENV`, and
`PREVIEW_DOMAIN_FALLBACK` when the domain is not `<code>.com`.

### 7. Secrets

Create `brands/<code>/.secrets/<env>.env`. Generate **independent**
passwords per role — `openssl rand -hex 24` each, not one value reused.
The mandatory list is in `envs/<env>/secrets/load-from-vault.sh`; add
`REGISTRY_USER` / `REGISTRY_PASS` if the registry is private.

### 8. Preview, then install

```bash
./brands/<code>.sh --preview          # read-only: docker, RAM, ports, DNS, license, TLS
./brands/<code>.sh --install --env=<env>
```

`--preview` is worth the extra round trip: it checks every precondition
above and reports what would block the install, without touching
anything.

### 9. Verify

```bash
ssh <host> 'cd /opt/<code>/csms && ./check.sh'        # expect: all green
# Run on the deployment host. Expect an active license.
docker exec backend curl --noproxy '*' -fsS --max-time 5 http://127.0.0.1:4977/api/v1/license/status \
  | jq -e '{status, edition} | select(.status == "active")'
curl -s https://api.<domain>/api/v1/manifest | grep -c "<some other brand>"   # expect 0
```

If the host sits behind NAT without hairpin — common with cheap
providers — `check.sh` reports `→ 000` for everything while the stack is
perfectly healthy. Run it with `--local`, or set `CHECK_LOCAL=1` in
`workdir/.env` so that every run (including the one at the end of
`update.sh`) probes through loopback.

### Pitfalls worth knowing in advance

- **A brand-new install is not the same code path as an update.** Live
  brands are installed once and updated forever, so install-only defects
  survive for months. If you find something odd, check whether an
  `update.sh` run makes it disappear — that tells you which of the two
  paths is broken.
- **Do not copy another brand's artwork.** `BRANDING_MARK` and the logo
  variables are what every frontend falls back to; a mark left in from a
  copied brand ships silently into the new deployment.
- **Independent role passwords are correct**, and were historically rare
  — every existing brand happens to use the same value for
  `POSTGRES_PASSWORD` and `DB_PASS_KERNEL`. Platform images older than
  the fix have a `db-migrate` guard that only works when those two match:
  it authenticates as `kernel` with the superuser password, swallows the
  error, prints "database does not exist" and exits **0**, so `update.sh`
  reports success having applied nothing. If your `db-migrate` logs say
  that while the database plainly exists, this is what you are looking
  at.
- **Russian emails arriving in Slovak** means the same vintage of image:
  the `cs`/`sk` locales were created after the i18n catalogue was loaded,
  so those strings landed on the `ru` row. A single `db-migrate` run
  repairs the data — provided the guard above is not swallowing it.

## Repository layout

```
<brand>/csms/
├── README.md                         Operator guide (this file, customise it)
├── .gitignore                        Keeps workdir/, .secrets/, conf/ out of git
├── docker-compose.yaml               14 services, image-based
├── .env.template                     Root defaults, incl. [R-0] registry block
├── install.sh                        First-time deployment
├── update.sh                         Version bump + rolling restart
├── check.sh                          Health verification
├── server-check.sh                   Read-only post-rollout pass: one run, short JSON
├── docker-*.sh                       up / down / logs / build helpers
│
├── .docker/                          Locally-built infra images
│   ├── nginx-certbot/                Reverse proxy + TLS renewal loop
│   │   ├── default.conf.template     Per-subdomain server blocks (envsubst $DOMAIN)
│   │   ├── nginx.conf                resolver + $*_upstream maps
│   │   └── entrypoint.sh             render config → certbot renew loop
│   ├── pgbouncer/                    Built; ARG-parameterised base image
│   └── auth/ db-migrate/ postgres/ test-run/
│                                     Not built by this compose — kept as the
│                                     shared canonical home (postgres/postgresql.conf
│                                     is referenced from compose as the tuning baseline)
│
├── envs/
│   ├── dev/
│   │   ├── .env.template             Overrides root (DOMAIN=localhost, …)
│   │   ├── platform.lock.json        Pinned PLATFORM_VERSION + refs
│   │   ├── render.sh                 Renders envs/templates/** into workdir/
│   │   ├── secrets/
│   │   │   └── load-from-vault.sh    Writes secrets into workdir/.env
│   │   └── hooks/
│   │       └── (per-env pre/post-install/update.sh, if any)
│   ├── stage/  (same structure)
│   ├── prod/   (same structure)
│   └── templates/                    Sources for render.sh — app .env files
│       ├── backend/db/sql/*.psql.template
│       ├── frontend/{webapp,driver,pay}/
│       └── landing/
│
├── hooks/                            Global (all envs)
│   ├── pre-install.sh
│   ├── post-install.sh
│   ├── pre-update.sh
│   └── post-update.sh
│
├── conf/                             Gitignored — staged by hooks/pre-install.sh
│                                     from .secrets/ (license.json, landing.env)
│
└── workdir/                          Gitignored — created by install.sh
    ├── .env                          Merged env (root + per-env + secrets)
    ├── .current-env                  "prod" (used by update.sh)
    ├── .installed-version            Current PLATFORM_VERSION
    ├── .installed-version.prev       For --rollback
    ├── db/                           Clone of apostol-csms/db @ pinned tag
    └── frontend/                     Clone of apostol-csms/frontend @ tag
```

## Workflow

### install.sh — first-time deployment

Runs the full pipeline end-to-end on a fresh server:

1. **Self-bootstrap** — if run via pipe, `git clone` into `/opt/<brand>/` and re-exec.
2. **Pre-flight** — Docker ≥24, compose v2, disk ≥20 GB, RAM ≥4 GB, required tools (`git jq envsubst curl`).
3. **Idempotency** — refuses if `workdir/` already exists (unless `--force`).
4. **Platform pin** — reads `envs/<env>/platform.lock.json` → `PLATFORM_VERSION` + git refs for db/frontend.
5. **Merge env** — `.env.template` + `envs/<env>/.env.template` → `workdir/.env`, chmod 600.
6. **Load secrets** — calls `envs/<env>/secrets/load-from-vault.sh`; asserts no `CHANGE_ME` remain.
7. **Clone sources** — `git clone --recurse-submodules apostol-csms/{db,frontend}@<ref>` → `workdir/`.
8. **Pull images** — `csms-backend` + `csms-ocpp` from GHCR (public — no auth needed).
9. **Pre-install hook** — `hooks/pre-install.sh` + `envs/<env>/hooks/pre-install.sh`.
10. **Build local** — `docker compose build` (db-init, frontend apps, infra).
11. **First boot** — `postgres` → wait healthy → `db-init` (run to completion) → `up -d` for the rest (db-migrate is chained via `depends_on: service_completed_successfully`).
12. **Post-install hook**.
13. **Record state** — writes `workdir/.current-env` + `workdir/.installed-version`.
14. **Verify** — runs `./check.sh` (warn-only; does not fail install).

Flags: `--env=<name>` (required), `--force`, `--dry-run`.

### update.sh — version bump

Symmetric to install.sh but for existing deployments:

1. `git pull` the brand-repo (ff-only).
2. **Resolve target version**: `envs/<env>/platform.lock.json` (default), `--platform=<ver>` (override), or `--rollback` (reads `workdir/.installed-version.prev`).
3. `--diff-compose` (standalone): curl the reference `docker-compose.yaml` from the platform release and `diff -u` against local.
4. Reload secrets (may have rotated).
5. `docker pull` new images.
6. `git fetch` + `git checkout` new refs in `workdir/{db,frontend}`.
7. Pre-update hook.
8. `docker compose build` (locally-built images). `--frontend-only` narrows to webapp/driver/pay/landing.
9. **`docker compose run --rm --no-deps db-migrate`** — blocking gate. On failure, exits 2 and **leaves the stack on the previous version**. Operator investigates, fixes, re-runs. postgres is started first if it is down, but **never recreated** — see "Recreating postgres" below.
10. Rolling restart — `up -d --no-deps --force-recreate <services>`.
11. Post-update hook.
12. Record `.installed-version.prev` ← old, `.installed-version` ← new.
    Then compare the running postgres container with the compose render: another postgres version under the tag or a changed `-c` setting that the run did not apply is printed as `WARN: postgres: … — NOT applied`; an upstream rebuild of the same version or an environment-only difference as a plain log line. A report only — it does not change the exit code.
13. `./check.sh`. A failure ends the update with exit 2 before step 14; warnings alone let step 14 run, and the update still ends with exit 2.
14. Remove platform images of every version except the current and the previous one, then `docker image prune -f`.

Flags: `--platform=<ver>`, `--frontend-only`, `--diff-compose`, `--rollback`, `--dry-run`.

### Recreating postgres

`update.sh` never recreates the database container: its server log lives in the container (`docker logs`)
and is lost with it, and recreating it under a running backend drops every connection. The price is that
a postgres change — a new postgres version under the tag, or a `-c` setting such as `PG_MAX_CONNECTIONS`
in `workdir/.env` — reaches a running stack only when you recreate postgres yourself. `update.sh` lists
what is pending: `WARN: postgres: … — NOT applied` for a setting or another postgres version; a plain
log line for an upstream rebuild of the same version or a difference in the environment only.

**Anything else that runs compose on postgres recreates it the moment its config or image differs** (a tag
moved by `compose pull` counts, even when `config-hash` matches): `docker-up.sh`, a plain
`docker compose up -d`, `--force-recreate`, a spot repair without `--no-recreate`. On an existing
deployment use `--no-deps --no-recreate` for postgres, or recreate it deliberately, in a maintenance
window. **Minor versions and `-c` settings only:** another major version (18 → 19) looks for a different
data directory and starts an empty cluster on the same volume — that is `pg_upgrade`, not this.

```bash
DC="docker compose --env-file workdir/.env"
DB="$(sed -n 's/^PGDATABASE=//p' workdir/.env | tail -1 | tr -d '"')"
BK=/root/backup-pg; umask 077; mkdir -p "$BK"                         # outside the repo
GW="$($DC config --services | grep -x platform-service || true)"     # the /api/v2 service, if enabled
docker exec postgres pg_dump -U postgres -Fc "$DB" > "$BK/$DB-$(date +%F).dump"   # 1. dump first
docker exec -i postgres pg_restore -l < "$BK/$DB-$(date +%F).dump" > /dev/null   #    … and check it reads
docker logs postgres > "$BK/postgres-$(date +%F).log" 2>&1            # 2. keep the server log
$DC stop backend ocpp $GW                                             # 3. nobody writes
docker exec postgres psql -U postgres -c CHECKPOINT                   # 4. a short shutdown
$DC up -d --wait --no-deps --force-recreate --timeout 120 postgres    #    ~a minute of downtime
$DC up -d --wait --no-deps --force-recreate pgbouncer
# 5. Start the backend first. Retry until its listeners are ready.
(
set -e
$DC up -d --no-deps backend
wait_for_listeners() {
timeout -k 5s 120s bash -s -- "$1" <<'WAIT_FOR_LISTEN'
phase=$1
listeners_ready() (
no() { echo "listen: FAIL — could not look: $*"; exit 2; }
db=$(docker exec backend printenv PGDATABASE) && [ -n "$db" ] || no "PGDATABASE of the backend container (no docker access?)"
started=$(docker inspect -f '{{.State.StartedAt}}' backend) || no "the start time of backend"
since=$(docker exec backend date -d "$started" '+%Y/%m/%d %H:%M:%S') || no "the start time of backend"
q() { docker exec postgres psql -X -U postgres -d "$db" -tA -v ON_ERROR_STOP=1 -c "$1"; }
live=$(q "SELECT string_agg(pid::text, ' ') FROM pg_stat_activity WHERE usename = 'apibot'") || no "database $db"
# The single-channel registry includes ocpp_command, which needs OCPP running.
silent=
if [ "$phase" = full ]; then
    silent=$(q "SELECT string_agg(c.code, ' ') FROM notify.channel c WHERE c.mode = 'single' AND NOT EXISTS (SELECT FROM notify.subscriber s WHERE s.channel = c.code AND s.state = 'active' AND s.seen > now() - c.alive)") || no "notify registry of $db"
fi
log=$(docker exec backend sh -c 'cd /var/log/csms && for f in postgres.log.5.gz postgres.log.4.gz postgres.log.3.gz postgres.log.2.gz postgres.log.1.gz postgres.log.1 postgres.log; do [ ! -f $f ] || zcat -f $f; done | grep -E "LISTEN |Listener Disconnected|NOT subscribed"') && [ -n "$log" ] || no "the backend journal"
printf '%s\n' "$log" |
awk -v since="$since" -v live=" $(echo $live) " -v silent="$silent" '
  !/^\[[0-9\/]+ [0-9:]+\] / || substr($0, 2, 19) < since { next }
  { w = $3 }
  /\] LISTEN (.*, )?http(, .*)?$/ { http[w] = 1 }
  /\] LISTEN [A-Za-z0-9_:]+(, [A-Za-z0-9_:]+)*$/ { up[w] = 0 }
  /\] LISTEN active on [0-9]+ channel/ { up[w] = 1; u = $8; sub(/^\[postgresql:\/\//, "", u); url[w] = u; pid[w] = $6; gsub(/[^0-9]/, "", pid[w]) }
  /LISTEN subscription lost|Listener Disconnected|NOT subscribed/ { up[w] = 0 }
  END {
    for (w in up) {
      if (!up[w]) { bad = bad " lost:worker" w; continue }
      split(url[w], a, "@"); n[a[1]]++
      if (http[w]) h = 1
      if (a[1] == "apibot" && a[2] ~ /^postgres:/ && !index(live, " " pid[w] " ")) bad = bad " no-session:pid" pid[w]
    }
    if (!n["apibot"]) bad = bad " no-apibot"
    if (!n["daemon"]) bad = bad " no-daemon"
    if (!h) bad = bad " no-http"
    if (silent != "") bad = bad " silent-single:" silent
    if (bad != "") { print "listen: FAIL —" bad; exit 1 }
    print "listen: ok — apibot " n["apibot"] ", daemon " n["daemon"]
  }'
)
until listeners_ready; do sleep 2; done
WAIT_FOR_LISTEN
}
wait_for_listeners backend || {
    echo "Backend listener check failed or timed out (120s). OCPP remains stopped. Check backend logs and retry step 5." >&2
    exit 1
}
$DC up -d --no-deps ocpp $GW
wait_for_listeners full || {
    echo "Full listener check failed or timed out (120s). Check backend and OCPP logs before resuming service." >&2
    exit 1
}
# 6. Wait until healthy, then verify: check.sh gives the verdict, also when the wait failed.
$DC up -d --wait --wait-timeout 180 --no-deps --no-recreate backend ocpp $GW || true
./check.sh
)
```

The next `update.sh` prints `postgres: running container matches compose`.

### check.sh — health verification

Selected checks:

| Check | Pass criterion |
|-------|----------------|
| `containers` | All compose services `running` + `healthy` |
| `postgres` | `pg_isready` from inside the container |
| `api` | `GET https://cloud.${DOMAIN}/healthz` → 200 |
| `healthz` | `GET http://127.0.0.1/healthz` → 200: the load balancer path on `:80`, backend and `ocpp` both answer; either one down or hung → 503 |
| `files` | Where the certificate exists, anonymous `/file/` → 401 with file headers, `/api/v1/ping` and `/healthz` → 404 |
| `auth` | `GET https://auth.${DOMAIN}/login` → 200 (the sign-in page) |
| `ocpp` | TCP `:9220` reachable |
| `frontend` | `GET https://${DOMAIN}/` → 200/301/302 |
| `tls` | Minimum expiry across sample subdomains ≥ 7 days |
| `disk` | Partition < 85% (warn) / 90% (fail) |
| `memory` | MemAvailable ≥ 1 GB |
| `version` | Running backend image tag matches `workdir/.installed-version` |

Exit codes: **0** = all green, **1** = ≥1 warn, **2** = ≥1 fail. `--json` emits a one-line JSON payload for Datadog/Prometheus.

### server-check.sh — read-only pass after a rollout

`./server-check.sh` (or `ssh <host> 'bash -s' < server-check.sh`) reads the host once and prints one JSON object: the
inventory, `check.sh --json`, resources, container and nginx log lines counted by their level field and normalised into
fingerprints (new or grown ones listed with a masked sample), nginx 5xx and latency per host, PostgreSQL activity and
counter deltas, and two `/metrics` scrapes. It writes nothing on the host and never prints a setting value. `--state-b64`
or `--state-file` take the previous run's `state` so that only what is new or grew comes back; see the header of the
script for the options.

When `DOMAIN=localhost`, HTTPS / TLS checks degrade to `warn` instead of `fail`.

## Secrets setup

`install.sh` / `update.sh` delegate the entire secrets problem to `envs/<env>/secrets/load-from-vault.sh`. The stub documents **5 reference implementations**:

### 1. Shell env (simplest — local dev)

```bash
# Pre-export secrets in your shell, then:
upsert_var POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
upsert_var DB_PASS_KERNEL   "$DB_PASS_KERNEL"
…
```

### 2. GitHub Actions

Same as shell env — declare secrets in the workflow `env:` block, they appear as env vars, the script upserts them.

### 3. HashiCorp Vault

```bash
: "${VAULT_ADDR:?}"  "${VAULT_TOKEN:?}"
upsert_var POSTGRES_PASSWORD "$(vault kv get -field=value secret/$BRAND_ENV/pg_super)"
upsert_var DB_PASS_KERNEL    "$(vault kv get -field=value secret/$BRAND_ENV/kernel)"
…
```

### 4. AWS Secrets Manager

```bash
get() {
  aws secretsmanager get-secret-value \
    --secret-id "csms/$BRAND_ENV/$1" --query SecretString --output text
}
upsert_var POSTGRES_PASSWORD "$(get pg-super)"
…
```

### 5. Self-hosted plaintext file

```bash
# /etc/csms/secrets.<env>.env — chmod 600, owned by the deploy user
. /etc/csms/secrets.$BRAND_ENV.env
upsert_var POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
…
```

**Mandatory secrets** (install refuses to start if any `CHANGE_ME` survive):

```
POSTGRES_PASSWORD
DB_PASS_{KERNEL,ADMIN,DAEMON,APIBOT,MAILBOT,OCPP,OCPI,HTTP,CPO,DRIVER,PGBOUNCER}
OAUTH2_SECRET_{SERVICE,WEB,ANDROID,IOS,OCPP}
SMTP_PASSWORD_{INFO,NOREPLY,SUPPORT}
NUXT_SMTP_PASS
GIT_TOKEN                    # read:repo on apostol-csms/{db,frontend}
```

**Optional** (leave empty if feature unused): Stripe, YooKassa, Google OAuth, map API keys.

## Per-env customisation

### Version drift between envs

Each env pins its own `PLATFORM_VERSION` in `envs/<env>/platform.lock.json`. Typical pattern:

```
dev     1.5.0-rc2     (aggressive — try next release)
stage   1.4.0-rc1     (stabilising — 1-2 weeks behind dev)
prod    1.3.7         (conservative — only stable)
```

Bump one env at a time, commit the lock.json change, run `./update.sh --env=<env>` on that host.

### Compose overrides

Drop `docker-compose.override.yaml` at repo root (global) or `envs/<env>/docker-compose.override.yaml` (per-env — not automatically picked up by default, see below) to add/modify services without touching the base `docker-compose.yaml`.

```yaml
# envs/dev/docker-compose.override.yaml — hot-reload for dev
services:
  backend:
    volumes:
      - ./workdir/backend-dev:/opt/csms
    environment:
      LOG_LEVEL: debug
```

To use a per-env override, set `COMPOSE_FILE` before install/update:

```bash
export COMPOSE_FILE="docker-compose.yaml:envs/$BRAND_ENV/docker-compose.override.yaml"
./update.sh
```

### Hook specialisation

`install.sh` and `update.sh` call **both** `hooks/<name>` AND `envs/<env>/hooks/<name>` (if the per-env file exists). Use the per-env layer for things that only apply to one environment:

```
envs/prod/hooks/pre-update.sh    # only prod: snapshot pg volume before update
envs/dev/hooks/post-install.sh   # only dev: seed test drivers + connectors
```

## Upgrading the platform

1. Watch the [apostol-csms/backend releases](https://github.com/apostol-csms/backend/releases) for new tags. Each release ships with:
   - `docker-compose.reference.yaml` — authoritative compose, for diff
   - `.env.template` — any new variables introduced
   - `platform.lock.json` — ready-to-drop pin file
   - `MIGRATION.md` — required for minor/major bumps (patch-only bumps are automatic)

2. Read `MIGRATION.md` for breaking changes.

3. Bump `envs/<env>/platform.lock.json` to the new version + commit digests:

   ```bash
   # The release workflow publishes a ready lock file as an asset.
   curl -fsSL https://github.com/apostol-csms/backend/releases/download/v1.3.8/platform.lock.json \
     > envs/stage/platform.lock.json
   git add envs/stage/platform.lock.json
   git commit -m "chore: bump stage to v1.3.8"
   ```

4. Diff the reference compose against yours — reconcile new vars/services:

   ```bash
   ./update.sh --diff-compose
   ```

5. Update:

   ```bash
   ./update.sh          # uses workdir/.current-env
   ./check.sh
   ```

6. On rollback: `./update.sh --rollback` restores the previous pin (via `workdir/.installed-version.prev`). Note that database migrations don't automatically reverse — you may need `pg_restore` from a pre-update snapshot (the pre-update hook should capture this).

### Semver semantics

| Bump | Meaning | Action |
|------|---------|--------|
| **Patch** (1.3.6 → 1.3.7) | Bugfix in SQL/C++, DB patches compatible, no env/compose changes | `./update.sh` |
| **Minor** (1.3.7 → 1.4.0) | New features / endpoints / possibly new env vars / new compose service | Read `MIGRATION.md`, apply env+compose deltas |
| **Major** (1.x → 2.0.0) | Breaking DB migration, renamed envs | Backup → careful read → possibly manual steps |

Pre-release tags (`vX.Y.Z-alpha`, `-rc1`, `-beta`) are **not** tagged `:latest` on GHCR and **are** flagged Prerelease on GitHub Releases.

## Troubleshooting

### `install.sh` fails at "load secrets"

The shipped `envs/<env>/secrets/load-from-vault.sh` is a working
multi-provider dispatcher, not a stub — it auto-detects `file` / `env` /
`vault` / `aws-sm`. A failure here usually means none of them matched:
no `.secrets/<env>.env`, no exported passwords, no `VAULT_ADDR`, no
`AWS_REGION`. Force the provider explicitly with
`BRAND_SECRETS_PROVIDER=file` to see which step gives up.

(Older brand repos may still carry the 120-line stub version of this
file, which fails by design until implemented. Compare against this
template if the script you have is short and full of commented-out
`upsert_var` lines.)

### `install.sh` fails with `CHANGE_ME`

```
[install] ERROR: workdir/.env still contains CHANGE_ME placeholders:
workdir/.env:42:POSTGRES_PASSWORD=CHANGE_ME
```

Your secrets loader didn't populate every mandatory variable. Check the `upsert_var` calls in `envs/<env>/secrets/load-from-vault.sh` against the mandatory-list above.

### `check.sh` reports `api: fail` but the service is up

Likely DNS not pointing at this host, or TLS cert not yet issued. Check:

```bash
dig +short A cloud.<domain>
curl -v https://cloud.<domain>/healthz
```

Fix DNS + certbot, then re-run `check.sh`.

### `db-migrate` fails during `update.sh`

```
[update] ERROR: db-migrate FAILED. The stack is still on the previous version.
```

Stack is **intact** at the previous version. Investigate:

```bash
docker compose --env-file workdir/.env logs db-migrate
# ... identify the failing patch ...
docker compose --env-file workdir/.env run --rm db-migrate --status
```

If the failure is in a platform patch, file an issue at `apostol-csms/db`. If it's your brand's custom patch, fix and re-run `update.sh`.

### `workdir/` inconsistent after aborted install

```bash
# Start over cleanly.
docker compose --env-file workdir/.env down -v
rm -rf workdir/
./install.sh --env=<env>
```

## Links

| Resource | URL |
|----------|-----|
| Platform backend (C++) | [apostol-csms/backend](https://github.com/apostol-csms/backend) |
| Platform DB (PL/pgSQL) | [apostol-csms/db](https://github.com/apostol-csms/db) |
| Platform frontend (Next.js / Vite / Nuxt) | [apostol-csms/frontend](https://github.com/apostol-csms/frontend) |
| OCPP Central System (C++) | [apostol-csms/cs](https://github.com/apostol-csms/cs) |
| libapostol (C++20 framework) | [apostoldevel/libapostol](https://github.com/apostoldevel/libapostol) |
| db-platform (PL/pgSQL framework) | [apostoldevel/db-platform](https://github.com/apostoldevel/db-platform) |

## License

This template itself is MIT-licensed. Platform components carry their own licenses (see each repo). Brand-specific content in `<brand>/csms` is owned by the brand.
