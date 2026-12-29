#!/usr/bin/env bash
#
# update.sh — update an existing brand deployment.
#
# Usage:
#   ./update.sh                       # use envs/<current>/platform.lock.json
#   ./update.sh --platform=X.Y.Z      # override the pinned version
#   ./update.sh --frontend-only       # rebuild + restart only frontend apps
#   ./update.sh --diff-compose        # show diff vs reference compose, exit
#   ./update.sh --rollback            # revert to previous installed version
#   ./update.sh --dry-run
#
# Pipeline — mirrors main() at the bottom of this file. Keep the two in step:
# this header is read far more often than the code under it, and it spent
# months describing the source-clone era that Phase 10 retired.
#
#   1. git pull brand-repo (ff-only)
#   2. resolve target version (lock | --platform | --rollback)
#      — --diff-compose reports and exits here
#   3. reload secrets (they may have rotated), re-pin PLATFORM_VERSION into
#      workdir/.env, refuse to continue if any CHANGE_ME survives
#   4. docker pull of EVERY image compose names: platform images (csms-*) must
#      arrive, a tag published for only some of them fails the whole run
#      right here; base/third-party images are tolerated from the local copy
#      when their pull fails or hangs (PULL_TIMEOUT, PULL_AUX_TIMEOUT). This is what makes
#      --platform=<pre-release> unusable unless every image carries that tag.
#   5. (nothing to git-pull: Phase 10 ships every platform component as an
#      image. landing is the only brand-built frontend and lives in ../landing)
#   6. render per-app env via envs/<env>/render.sh, when the brand has one
#   7. hooks/pre-update.sh
#   8. docker compose build — landing + local infra (nginx, pgbouncer),
#      then payment-test when its profile is on (a failed build only warns);
#      with --frontend-only, landing alone
#   9. docker compose run --rm --no-deps db-migrate   ← blocking gate
#      (postgres is started if down but never recreated here)
#      (on failure: exit 2, stack keeps running at old version)
#      (then: create the pg_stat_statements extension where its library is
#      preloaded; a failure only warns)
#  10. rolling restart, TWO-PHASE: upstreams → wait until SPAs report healthy
#      → only then nginx (see the comment at rolling_restart for why). Inside
#      phase 1 ocpp waits for backend: it is recreated only once the new
#      backend is subscribed to LISTEN.
#      platform-service (the Go /api/v2 service, profile `gateway`) rides
#      phase 1a last, after backend + pgbouncer — filter_present_services
#      drops it automatically where the profile is off; report-service (the
#      PDF renderer behind backend) follows it in the same phase
#  11. hooks/post-update.sh
#  12. record version (and prev, for --rollback)
#      — then report postgres config this run left unapplied (a new image,
#      a changed `-c` setting): postgres is never recreated here. Report only.
#  13. ./check.sh — a failure ends the update here with exit 2; a mere warning
#      lets step 14 run first, and the update still ends with exit 2
#      (CHECK_LOCAL=1 in workdir/.env makes check.sh probe through loopback:
#      for a host that cannot reach its own public address)
#  14. remove platform images of versions other than current and previous,
#      then docker image prune -f

set -euo pipefail

# ─── Globals ─────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="$SCRIPT_DIR/workdir"

OVERRIDE_VERSION=""
FRONTEND_ONLY=0
DIFF_COMPOSE=0
ROLLBACK=0
DRY_RUN=0
VERIFY_WARNED=0   # set by verify_update when check.sh only warned

# ─── Logging ─────────────────────────────────────────────────────────

if [[ -t 1 ]]; then
  C_GREEN=$'\033[32m'; C_RED=$'\033[31m'; C_YELLOW=$'\033[33m'; C_RESET=$'\033[0m'
else
  C_GREEN=; C_RED=; C_YELLOW=; C_RESET=
fi

log()  { printf '%s[update]%s %s\n' "$C_GREEN"  "$C_RESET" "$*"; }
warn() { printf '%s[update] WARN:%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
err()  { printf '%s[update] ERROR:%s %s\n' "$C_RED"   "$C_RESET" "$*" >&2; }
run()  { if [[ $DRY_RUN -eq 1 ]]; then echo "[dry-run] $*"; else "$@"; fi; }

compose_cmd() { docker compose --env-file "$WORKDIR/.env" "$@"; }

# ─── Help ────────────────────────────────────────────────────────────

display_help() {
  cat <<EOF
Apostol CSMS brand updater.

Usage:
  ./update.sh [options]

Options:
  --platform=<ver>   Override version (normally read from
                     envs/<env>/platform.lock.json)
  --frontend-only    Rebuild + restart only frontend apps
  --diff-compose     Show diff against reference compose and exit
  --rollback         Revert to previous installed version (reads
                     workdir/.installed-version.prev)
  --dry-run          Print planned commands without executing
  -h, --help         This message
EOF
}

# ─── Arg parsing ─────────────────────────────────────────────────────

for ARG in "$@"; do
  case "$ARG" in
    --platform=*)     OVERRIDE_VERSION="${ARG#*=}" ;;
    --frontend-only)  FRONTEND_ONLY=1 ;;
    --diff-compose)   DIFF_COMPOSE=1 ;;
    --rollback)       ROLLBACK=1 ;;
    --dry-run)        DRY_RUN=1 ;;
    -h|--help)        display_help; exit 0 ;;
    *)                err "Unknown argument: $ARG"; display_help >&2; exit 1 ;;
  esac
done

# ─── Preconditions ───────────────────────────────────────────────────

require_installed() {
  if [[ ! -f "$WORKDIR/.current-env" ]]; then
    err "No existing install found (workdir/.current-env missing). Run ./install.sh first."
    exit 1
  fi
  BRAND_ENV="$(cat "$WORKDIR/.current-env")"
  INSTALLED_VERSION="$(cat "$WORKDIR/.installed-version" 2>/dev/null || echo "")"
}

# ─── Step 1: git pull brand-repo ─────────────────────────────────────

pull_brand_repo() {
  log "pull brand-repo"
  if [[ ! -d "$SCRIPT_DIR/.git" ]]; then
    warn "brand-repo is not a git checkout — skipping git pull"
    return 0
  fi
  run git -C "$SCRIPT_DIR" pull --ff-only
}

# ─── Step 2: Resolve target version ──────────────────────────────────

resolve_target() {
  if [[ $ROLLBACK -eq 1 ]]; then
    local PREV="$WORKDIR/.installed-version.prev"
    [[ -f "$PREV" ]] || { err "No previous version recorded (workdir/.installed-version.prev missing)"; exit 1; }
    PLATFORM_VERSION="$(cat "$PREV")"
    # For rollback, git refs must match the PREV version's platform.lock.
    # If the operator already reverted envs/$BRAND_ENV/platform.lock.json in
    # brand-repo before running --rollback, read that; otherwise derive refs
    # from PLATFORM_VERSION tag itself (fall-back assumption).
    if jq -e '.platform_version' "$SCRIPT_DIR/envs/$BRAND_ENV/platform.lock.json" \
         | grep -qw "\"$PLATFORM_VERSION\""; then
      DB_REF="$(jq -r '.sources["apostol-csms/db"].ref' \
        "$SCRIPT_DIR/envs/$BRAND_ENV/platform.lock.json")"
      FRONTEND_REF="$(jq -r '.sources["apostol-csms/frontend"].ref' \
        "$SCRIPT_DIR/envs/$BRAND_ENV/platform.lock.json")"
    else
      DB_REF="v$PLATFORM_VERSION"
      FRONTEND_REF="v$PLATFORM_VERSION"
      warn "rollback: platform.lock.json current != $PLATFORM_VERSION; "\
"using default refs v$PLATFORM_VERSION. Commit lock.json revert in brand-repo to make this explicit."
    fi
    log "rollback target: $PLATFORM_VERSION (was $INSTALLED_VERSION)"
    return 0
  fi

  local LOCK="$SCRIPT_DIR/envs/$BRAND_ENV/platform.lock.json"
  [[ -f "$LOCK" ]] || { err "$LOCK not found"; exit 1; }

  if [[ -n "$OVERRIDE_VERSION" ]]; then
    PLATFORM_VERSION="$OVERRIDE_VERSION"
    DB_REF="v$PLATFORM_VERSION"
    FRONTEND_REF="v$PLATFORM_VERSION"
    log "override: --platform=$PLATFORM_VERSION (refs default to tag name)"
  else
    PLATFORM_VERSION="$(jq -r '.platform_version' "$LOCK")"
    # v2 platform.lock.json (Phase 10) drops the `sources` block — every
    # platform component is a GHCR image now.  Older v1 locks still have
    # it; honour both.
    DB_REF="$(jq -r '.sources["apostol-csms/db"].ref // empty' "$LOCK")"
    FRONTEND_REF="$(jq -r '.sources["apostol-csms/frontend"].ref // empty' "$LOCK")"
    AUTH_REF="$(jq -r '.sources["apostol-csms/auth"].ref // empty' "$LOCK")"
    [[ -z "$DB_REF"       ]] && DB_REF="v${PLATFORM_VERSION}"
    [[ -z "$FRONTEND_REF" ]] && FRONTEND_REF="v${PLATFORM_VERSION}"
    [[ -z "$AUTH_REF"     ]] && AUTH_REF="v${PLATFORM_VERSION}"
  fi

  for V in PLATFORM_VERSION DB_REF FRONTEND_REF; do
    if [[ "${!V}" == "null" || -z "${!V}" ]]; then
      err "could not resolve $V"; exit 1
    fi
  done

  log "target: $PLATFORM_VERSION${INSTALLED_VERSION:+ (was $INSTALLED_VERSION)}"
  export PLATFORM_VERSION
}

# ─── Step 3: Diff compose (standalone) ───────────────────────────────

diff_compose_and_exit() {
  [[ $DIFF_COMPOSE -eq 1 ]] || return 0
  local REF_URL="https://raw.githubusercontent.com/apostol-csms/backend/v$PLATFORM_VERSION/docker-compose.reference.yaml"
  log "diff compose vs $REF_URL"
  local TMP; TMP="$(mktemp)"
  if ! curl -fsSL "$REF_URL" -o "$TMP" 2>/dev/null; then
    warn "reference compose not found at $REF_URL — check if release assets were published for v$PLATFORM_VERSION"
    rm -f "$TMP"; exit 0
  fi
  diff -u "$TMP" "$SCRIPT_DIR/docker-compose.yaml" || true
  rm -f "$TMP"
  exit 0
}

# ─── Step 4: Reload secrets ──────────────────────────────────────────

reload_secrets() {
  log "reload secrets"
  local VAULT="$SCRIPT_DIR/envs/$BRAND_ENV/secrets/load-from-vault.sh"
  [[ -x "$VAULT" ]] || { err "$VAULT missing or not executable"; exit 1; }
  run env WORKDIR="$WORKDIR" SCRIPT_DIR="$SCRIPT_DIR" BRAND_ENV="$BRAND_ENV" "$VAULT"
  if [[ $DRY_RUN -eq 0 ]]; then
    if grep -qE '^[A-Z_][A-Z_0-9]*=("?)CHANGE_ME\1$' "$WORKDIR/.env"; then
      err "workdir/.env still contains CHANGE_ME:"
      grep -nE '^[A-Z_][A-Z_0-9]*=("?)CHANGE_ME\1$' "$WORKDIR/.env" | head -5 >&2
      exit 1
    fi
    # Re-pin PLATFORM_VERSION in case lock changed.
    sed -i -E "s/^PLATFORM_VERSION=.*/PLATFORM_VERSION=$PLATFORM_VERSION/" "$WORKDIR/.env"
  fi
}

# ─── Step 5: Registry login + pull platform images ───────────────────

# ─── Image registry login ────────────────────────────────────────────
#
# Needed when REGISTRY points at a private registry — a brand's own
# mirror, typically. For the public ghcr.io the step is skipped: with the
# variables unset there is no login and nothing changes.
#
# Values are read from workdir/.env rather than the script environment:
# envs/<env>/secrets/load-from-vault.sh puts them there via the REGISTRY_
# prefix, and credentials must never sit in a committed template.
env_get() {
  [[ -r "$WORKDIR/.env" ]] || return 0
  sed -n "s/^$1=//p" "$WORKDIR/.env" | tail -1 | sed -e 's/^"//' -e 's/"$//'
}

registry_login() {
  local RU RP HOST
  RU="$(env_get REGISTRY_USER)"; RP="$(env_get REGISTRY_PASS)"
  if [[ -z "$RU" || -z "$RP" ]]; then
    log "registry login: skipped (REGISTRY_USER/REGISTRY_PASS not set)"
    return 0
  fi
  HOST="$(env_get REGISTRY)"; HOST="${HOST:-ghcr.io}"
  HOST="${HOST%%/*}"          # registry.example.ru/base → registry.example.ru
  log "registry login: $HOST as $RU"
  printf '%s' "$RP" | docker login "$HOST" -u "$RU" --password-stdin
}

# Platform images (<REGISTRY>/csms-*) must arrive: a failed or hung pull
# stops the update. Every other image (base images, third-party tools) is
# pulled with a time limit; if that fails or hangs, a copy already on the
# host is used and the run goes on — an unchanged `postgres:18` must not
# hold a roll-out. A missing aux image with no local copy still stops it.
PULL_TIMEOUT="${PULL_TIMEOUT:-1800}"        # seconds per platform image
PULL_AUX_TIMEOUT="${PULL_AUX_TIMEOUT:-180}" # seconds per other image

pull_one() {   # pull_one <image> <platform|aux>
  local IMG="$1" KIND="$2" LIMIT="$PULL_TIMEOUT"
  [[ "$KIND" == aux ]] && LIMIT="$PULL_AUX_TIMEOUT"
  log "pull $IMG ($KIND, limit ${LIMIT}s)"
  if [[ $DRY_RUN -eq 1 ]]; then run timeout "$LIMIT" docker pull --quiet "$IMG"; return 0; fi
  if timeout --foreground -k 10 "$LIMIT" docker pull --quiet "$IMG" >/dev/null; then return 0; fi
  if [[ "$KIND" == aux ]] && docker image inspect "$IMG" >/dev/null 2>&1; then
    warn "pull $IMG failed or timed out — keeping the local copy"
    return 0
  fi
  warn "pull $IMG failed ($KIND)"
  return 1
}

pull_images() {
  registry_login
  log "pull images for $PLATFORM_VERSION"
  # The image list comes from compose itself (PLATFORM_VERSION, REGISTRY and
  # BASE_REGISTRY resolved from workdir/.env); services with a build:
  # context are not pulled.
  local IMGS=() IMG PROFILES
  local CFG
  if ! CFG="$(compose_cmd config --format json)"; then
    echo "ERROR: compose config failed — cannot list the images to pull" >&2; exit 1
  fi
  mapfile -t IMGS < <(jq -r '.services[] | select(.build == null) | .image // empty' <<<"$CFG" | sort -u)
  if [[ ${#IMGS[@]} -eq 0 ]]; then
    echo "ERROR: compose lists no images to pull (is jq installed?)" >&2; exit 1
  fi
  local FAILED=0
  for IMG in "${IMGS[@]}"; do
    if [[ "${IMG##*/}" == csms-* ]]; then pull_one "$IMG" platform || FAILED=1
    else pull_one "$IMG" aux || FAILED=1; fi
  done
  # Profile-restricted services (platform-service on `gateway`) are not in
  # the default set — pull them explicitly so an enabled brand never falls
  # back to a stale local tag.
  PROFILES="$(env_get COMPOSE_PROFILES || true)"
  if [[ ",${PROFILES:-}," == *",gateway,"* ]]; then
    log "gateway profile active — pull platform-service explicitly"
    IMG="$(compose_cmd --profile gateway config --format json \
      | jq -r '.services["platform-service"].image // empty')" || IMG=""
    if [[ -n "$IMG" ]]; then pull_one "$IMG" platform || FAILED=1
    else warn "platform-service image not resolved"; FAILED=1; fi
  fi
  if [[ $FAILED -ne 0 ]]; then
    echo "ERROR: image pull failed — update stopped before any change to the running site" >&2
    exit 1
  fi
}

# ─── Step 6: Update brand-specific sources (landing only) ────────────
#
# Phase 10 — db, frontend, auth are all GHCR images.  Only landing is
# still source-built per <brand>/landing repo.

update_sources() {
  log "  (no platform repos to update in pure-image mode)"
}

# ─── Step 7: Build infra + landing ───────────────────────────────────

rebuild_local() {
  local SERVICES
  if [[ $FRONTEND_ONLY -eq 1 ]]; then
    # Pure-image SPAs — recreate-only via restart_services; nothing to
    # build.  Landing is the sole brand-built frontend.
    SERVICES="landing"
  else
    SERVICES="landing nginx pgbouncer"
  fi
  # Drop services not declared in this brand's compose (e.g. a brand
  # without a landing). Skip build entirely if nothing remains buildable.
  SERVICES="$(filter_present_services "$SERVICES")"
  if [[ -z "$SERVICES" ]]; then
    log "docker compose build: (no buildable services declared — skipping)"
    return 0
  fi
  log "docker compose build: $SERVICES"
  # shellcheck disable=SC2086
  run compose_cmd build $SERVICES
}

# ─── Step 8: DB migrate (blocking gate) ──────────────────────────────

run_db_migrate() {
  if [[ $FRONTEND_ONLY -eq 1 ]]; then
    log "skip db-migrate (--frontend-only)"
    return 0
  fi
  # `compose run` without --no-deps walks depends_on (db-migrate →
  # db-init → postgres) and RECREATES postgres whenever its config-hash
  # label disagrees with the current render — measured on every
  # site: postgres was recreated on every update, image unchanged, while
  # backend and ocpp were still running on the old version (they lost the
  # database under them), and postgres' json log — its only log,
  # logging_collector=off — went with the old container. So: make sure
  # postgres is up WITHOUT recreating it, then run the gate alone. db-init is
  # first-install only (install.sh) and is not re-run here any more.
  # Consequence: a postgres image or `-c` tuning change in compose no longer
  # reaches a running stack through update.sh — recreating the database is a
  # deliberate step of its own (stop backend/ocpp first, save `docker logs`).
  local PG_SVC
  PG_SVC="$(filter_present_services postgres)"   # empty with an external database
  if [[ -n "$PG_SVC" ]]; then
    # --wait: db-init used to wait for service_healthy on our behalf. Without
    # it a postgres still starting makes migrate.sh print "does not exist" and
    # exit 0 — the gate would pass with no patches applied.
    run compose_cmd up -d --wait --wait-timeout 120 --no-deps --no-recreate "$PG_SVC"
  fi
  log "run db-migrate (one-shot)"
  if ! run compose_cmd run --rm --no-deps db-migrate; then
    err "db-migrate FAILED. The stack is still on the previous version. "\
"Investigate logs, fix, and re-run update.sh. DO NOT force-restart services."
    exit 2
  fi
}

# ─── Step 9: Rolling restart ─────────────────────────────────────────
#
# TWO-PHASE. nginx must NOT be recreated in the same compose batch as
# its upstreams — docker embedded DNS can reassign freed IPs across
# siblings, and an nginx that came up too early will cache a resolve
# that now points at the wrong container (bare ${DOMAIN} serving the
# auth SPA is the canonical symptom). Sequence:
#
#   Phase 1: --force-recreate upstreams (backend, SPAs, pg*), then —
#            once backend listens — ocpp.
#            Wait until every SPA reports healthy (from its
#            `x-spa-healthcheck` in docker-compose.yaml).
#   Phase 2: --force-recreate nginx. Its resolver cache starts fresh
#            and DNS is already settled.
#
# If any SPA fails to become healthy within WAIT_HEALTHY_MAX_S, we
# exit 2 WITHOUT recreating nginx. The old nginx keeps serving from
# the previous (still-running) upstreams, so the stack never enters
# a half-broken state. Operator investigates, reruns update.sh.

SPA_SERVICES="landing frontend driver pay auth"
WAIT_HEALTHY_MAX_S=120

# Filter SPA_SERVICES + UPSTREAM lists down to services actually present
# in the brand's docker-compose.yaml. Brands that omit `landing` (e.g.
# a brand without a public site) would otherwise hard-fail rolling_restart with "no such service".
filter_present_services() {
  local LIST="$1" PRESENT="" ALL
  ALL="$(compose_cmd config --services 2>/dev/null)"
  for svc in $LIST; do
    if echo "$ALL" | grep -qx "$svc"; then
      PRESENT="$PRESENT $svc"
    fi
  done
  echo "${PRESENT# }"
}

# wait_services_healthy <label> <services> <on-timeout hint>
# A service is ready when it runs and is either healthy or has no healthcheck at all — the same rule as
# check.sh [containers] (`State == running` and `Health` empty or `healthy`), so a green wait is a green
# check. Anything else — `starting`, `unhealthy`, `state:restarting`, `absent` — is pending. The wait used
# to cover the SPAs only; ocpp (start_period 30 s) and platform-service were still `starting` when check.sh ran
# right after phase 1/2 → a false "✗ containers" that went green a minute later.
wait_services_healthy() {
  local LABEL="$1" SERVICES="$2" HINT="${3:-}"
  [[ $DRY_RUN -eq 1 ]] && { log "[dry-run] skip wait $LABEL healthy"; return 0; }
  log "  wait $LABEL healthy (max ${WAIT_HEALTHY_MAX_S}s)…"
  local t=0 pending status svc
  while (( t < WAIT_HEALTHY_MAX_S )); do
    pending=""
    for svc in $SERVICES; do
      status="$(compose_cmd ps --format json "$svc" 2>/dev/null \
                | jq -rs 'flatten
                          | if length == 0 then "absent"
                            else map(if .State != "running" then "state:" + .State
                                     elif (.Health // "") == "" or .Health == "healthy" then "healthy"
                                     else .Health end)
                                 | map(select(. != "healthy")) | .[0] // "healthy" end' 2>/dev/null || echo unknown)"
      status="${status%%$'\n'*}"
      [[ "$status" == "healthy" ]] || pending="$pending $svc=$status"
    done
    if [[ -z "$pending" ]]; then
      log "  all $LABEL healthy after ${t}s"
      return 0
    fi
    sleep 3; t=$((t+3))
  done
  err "$LABEL did not reach healthy within ${WAIT_HEALTHY_MAX_S}s:$pending"
  [[ -z "$HINT" ]] || err "  $HINT"
  err "  Investigate: docker compose --env-file workdir/.env logs $SERVICES --tail=80"
  exit 2
}

wait_spas_healthy() {
  wait_services_healthy "SPAs" "$(filter_present_services "$SPA_SERVICES")" \
    "nginx phase SKIPPED — old nginx keeps routing."
}

# ─── Backend LISTEN gate ──────────────────────────────────────
#
# ocpp goes up only after the new backend has subscribed. A fresh ocpp
# takes every station's reconnect at once, and each one runs OCPP logic in
# the database. Whatever that logic queues for sending — a payment capture,
# a Get* command to a station — is an http.request row announced by NOTIFY
# on channel "http" and picked up by backend's PGFetch. With nobody
# listening the NOTIFY is simply gone and the row stays in state 1 for good
# (stations were back 2–3 s before backend listened, rows stranded, some of
# them captures). A backend-side fix (PGFetch rescans the queue at start)
# covers the same case; this gate is the second line. Hence, inside phase 1:
#
#   1a. recreate every upstream except ocpp — backend together with
#       pgbouncer (restarting pgbouncer alone leaves some listeners deaf);
#   1b. wait until the NEW backend listens: its PostgreSQL journal, read
#       from the line count taken before 1a, confirms a listener
#       connection subscribed to channel "http";
#   1c. only then recreate ocpp. Until then the old ocpp keeps the stations.
#
# What the gate does NOT close: while backend itself restarts in 1a, the old
# ocpp keeps working, and an http.request it queues in those seconds (a
# StopTransaction's capture) still loses its NOTIFY. That window is ordinary
# traffic, not the reconnect burst — only the backend-side fix (PGFetch rescans the queue at
# start) closes it. Also, the old ocpp goes through pgbouncer, which is
# recreated in 1a under it: idle connections reconnect, an in-flight query
# fails once and the station repeats its message.
#
# Readiness is read from the backend's PostgreSQL journal, not from
# pg_stat_activity: libapostol ships a process's channels as one batch
# (`LISTEN file, http`) and the journal answers it (`LISTEN active on N
# channel(s)`, or `NOT subscribed: "<channel>"`), both tagged with the
# connection's pid. pg_stat_activity shows only the LAST statement of a
# session, and a listener connection keeps running others after the batch
# (`set_config('idle_session_timeout', …)` every 15 s, `notify.heartbeat`),
# so a query-text match goes blind within seconds. The journal is a file on
# the backend's log volume (it survives the recreation): the gate remembers
# its length before 1a and reads only the lines after it (a shorter file —
# rotated — is read from the start). No "http" subscription confirmed within
# WAIT_LISTEN_MAX_S → exit 2 with ocpp and nginx untouched. The per-user
# counts of confirmed listener connections are logged for the record.

LISTEN_CHANNEL="http"
WAIT_LISTEN_MAX_S=60
BACKEND_PG_LOG="/var/log/csms/postgres.log"

# Rows as "<col> <col>", one per line; empty on any failure — no postgres
# service in compose (an external database) or the database not answering.
pg_query() {
  local PGDB
  PGDB="$(sed -n 's/^PGDATABASE=//p' "$WORKDIR/.env" | tail -1 | sed -e 's/^"//' -e 's/"$//')"
  compose_cmd exec -T postgres psql -X -U postgres -d "${PGDB:-csms}" -tA -F ' ' -c "$1" 2>/dev/null || true
}

# Lines in the backend's PostgreSQL journal now; empty when it cannot be read.
backend_pg_log_lines() {
  compose_cmd exec -T backend sh -c "wc -l < $BACKEND_PG_LOG" 2>/dev/null | tr -dc '0-9' || true
}

# Reads a journal tail on stdin, prints "http <n>" (connections whose batch
# named the channel and was confirmed, no `NOT subscribed` for it in the
# tail), then "<user> <n>" for every user with confirmed listener connections.
# POSIX awk (mawk, busybox).
LISTEN_GATE_AWK="$(cat <<'AWK'
function tag(s) { sub(/^.*(notice|error): \[/, "", s); sub(/\].*$/, "", s); return s }
function usr(s) { sub(/^.*\[postgresql:\/\//, "", s); sub(/@.*$/, "", s); return s }
$0 ~ ("NOT subscribed:.*\"" ch "\"") { bad = 1 }
/(notice|error): \[[0-9]+\] \[[0-9]+\] \[postgresql:\/\/[^]]*\] LISTEN active on [0-9]+ channel/ {
  t = tag($0)
  if (!(t in seen)) { seen[t] = 1; users[usr($0)]++ }
  if (t in asked) ok[t] = 1
  next
}
/notice: \[[0-9]+\] \[[0-9]+\] \[postgresql:\/\/[^]]*\] LISTEN / {
  if ($0 ~ ("\\] LISTEN (.*, )?" ch "(, .*)?$")) asked[tag($0)] = 1
}
END {
  n = 0
  if (!bad) for (p in ok) n++
  print "http", n
  for (u in users) print u, users[u]
}
AWK
)"

# The report for the journal lines after line $1.
backend_listener_report() {
  local from="$1" total
  total="$(backend_pg_log_lines)"
  [[ -n "$total" ]] || return 0
  (( total >= from )) || from=0
  compose_cmd exec -T backend tail -n "+$((from + 1))" "$BACKEND_PG_LOG" 2>/dev/null \
    | awk -v ch="$LISTEN_CHANNEL" "$LISTEN_GATE_AWK" || true
}

wait_backend_listening() {
  local T0="$1"
  [[ $DRY_RUN -eq 1 ]] && { log "[dry-run] skip wait_backend_listening"; return 0; }
  log "  wait backend LISTEN \"$LISTEN_CHANNEL\" (max ${WAIT_LISTEN_MAX_S}s; journal after line ${T0:-0})…"
  local t=0 rep http
  while (( t < WAIT_LISTEN_MAX_S )); do
    rep="$(backend_listener_report "${T0:-0}")"
    http="$(awk '$1 == "http" { print $2 }' <<<"$rep")"
    if (( ${http:-0} >= 1 )); then
      log "  backend listening after ${t}s: $(awk '$1 != "http"' <<<"$rep" | tr '\n' ' ')"
      return 0
    fi
    sleep 2; t=$((t+2))
  done
  err "backend did not confirm LISTEN \"$LISTEN_CHANNEL\" within ${WAIT_LISTEN_MAX_S}s"
  err "  ocpp and nginx NOT recreated — the old ocpp keeps the stations. Investigate:"
  err "  docker compose --env-file workdir/.env exec backend tail -n 80 $BACKEND_PG_LOG"
  exit 2
}

# ─── payment-test (profile `payment-test`) ───────────────────────────
#
# A test-only service built on the host from .docker/payment-test. Kept apart
# from the infra build and the rolling restart on purpose: it holds its state
# in memory, so it is recreated only when its image or configuration changed
# (a plain `up -d`, no --force-recreate), and a failed build — the Python
# packages come from the package index — costs a warning, not the update.
PAYMENT_TEST_BUILD_FAILED=0

rebuild_payment_test() {
  [[ $FRONTEND_ONLY -eq 1 ]] && return 0
  [[ -n "$(filter_present_services payment-test)" ]] || return 0   # profile off
  log "docker compose build: payment-test"
  if ! run compose_cmd build payment-test; then
    PAYMENT_TEST_BUILD_FAILED=1
    warn "payment-test build failed — the running container (if any) is left as it is"
  fi
}

refresh_payment_test() {
  [[ $FRONTEND_ONLY -eq 1 ]] && return 0
  [[ -n "$(filter_present_services payment-test)" ]] || return 0   # profile off
  if [[ $PAYMENT_TEST_BUILD_FAILED -eq 1 ]]; then
    warn "payment-test: not started (build failed)"
    return 0
  fi
  if [[ -z "$(env_get PAYMENT_TEST_SERVICE_KEY)" ]]; then
    warn "payment-test profile is on but PAYMENT_TEST_SERVICE_KEY is empty in workdir/.env — not started"
    return 0
  fi
  # The backend dials the service through PGFetch; the outbound filter refuses
  # an internal address that fetch.allow does not name (FETCH_ALLOW_EXTRA).
  # Only the exact host:port entry is recognised here; the entrypoint splits
  # the list on commas and spaces, so the check does the same.
  if [[ "$(env_get FETCH_DENY_INTERNAL)" != "false" ]]; then
    local pt_port pt_entry pt_list
    pt_port="$(env_get PAYMENT_TEST_PORT)"
    pt_entry="payment-test:${pt_port:-8000}"
    pt_list="$(env_get FETCH_ALLOW_EXTRA | tr ',' ' ' | tr -d "'\"")"
    if [[ " $pt_list " != *" $pt_entry "* ]]; then
      warn "payment-test profile is on but FETCH_ALLOW_EXTRA in workdir/.env lacks $pt_entry — backend calls to it are refused by fetch.deny_internal (add it, then recreate backend: the list is built at its start)"
    fi
  fi
  log "payment-test: up -d (recreated only if its image or configuration changed)"
  run compose_cmd up -d --no-deps payment-test || warn "payment-test did not start"
}

rolling_restart() {
  local UPSTREAM LATE=""
  if [[ $FRONTEND_ONLY -eq 1 ]]; then
    UPSTREAM="$SPA_SERVICES"
  else
    UPSTREAM="backend ai-service $SPA_SERVICES pgbouncer platform-service report-service"
    LATE="ocpp"
  fi
  # Drop services not declared in the brand's docker-compose.yaml.
  UPSTREAM="$(filter_present_services "$UPSTREAM")"
  [[ -n "$LATE" ]] && LATE="$(filter_present_services "$LATE")"
  if [[ -n "$LATE" ]]; then
    local T0=""
    # Journal length before 1a: the gate reads only what the new backend writes.
    [[ $DRY_RUN -eq 0 ]] && T0="$(backend_pg_log_lines)"
    log "rolling restart (phase 1a — upstreams, $LATE held back): $UPSTREAM"
    # shellcheck disable=SC2086
    run compose_cmd up -d --no-deps --force-recreate $UPSTREAM
    wait_backend_listening "$T0"
    log "rolling restart (phase 1b — $LATE, backend is listening)"
    # shellcheck disable=SC2086
    run compose_cmd up -d --no-deps --force-recreate $LATE
  else
    log "rolling restart (phase 1 — upstreams): $UPSTREAM"
    # shellcheck disable=SC2086
    run compose_cmd up -d --no-deps --force-recreate $UPSTREAM
  fi
  wait_spas_healthy
  log "rolling restart (phase 2 — nginx)"
  run compose_cmd up -d --no-deps --force-recreate nginx
  refresh_payment_test
  RECREATED="$UPSTREAM ${LATE:+$LATE }nginx"   # verify_update waits for these before check.sh looks at them
}

# ─── Step 9b: Patch baseline ─────────────────────────────────────────
#
# Отметка «столько патчей числилось сразу после штатной миграции». check.sh
# сравнивает с ней и объявляет всё, что появилось позже, применённым в обход
# конвейера. Снимается только когда db-migrate реально отработал.

record_patch_baseline() {
  [[ $DRY_RUN -eq 1 || $FRONTEND_ONLY -eq 1 ]] && return 0
  local PGDB CNT
  PGDB="$(sed -n 's/^PGDATABASE=//p' "$WORKDIR/.env" | tail -1 | sed -e 's/^"//' -e 's/"$//')"
  CNT="$(compose_cmd exec -T postgres psql -U postgres -d "${PGDB:-csms}" \
           -tAc 'SELECT count(*) FROM db.patch_log' 2>/dev/null | tr -dc '0-9' || true)"
  if [[ -n "$CNT" ]]; then
    echo "$CNT" > "$WORKDIR/.patch-count"
    log "patch baseline: $CNT"
  else
    warn "patch baseline: could not read db.patch_log — skipped"
  fi
}

# ─── Step 9c: Statement statistics ───────────────────────────────────
#
# compose preloads the pg_stat_statements library, but the extension is
# created per database, and its view is what shows the slow statements. Create
# it where the library is loaded, in schema public like the other extensions
# (the server's search_path lists kernel first). Only a superuser can: the
# migration role is not one and the extension is not on the trusted list, so
# this cannot be a patch. Idempotent; every failure is a warning — the step
# runs between the migration and the restart and must never stop the update.

ensure_stat_statements() {
  if [[ $DRY_RUN -eq 1 ]]; then log "[dry-run] ensure pg_stat_statements"; return 0; fi
  [[ $FRONTEND_ONLY -eq 1 ]] && return 0
  [[ -n "$(filter_present_services postgres)" ]] || return 0   # external database: not ours to change
  local PGDB LOADED ERR
  PGDB="$(env_get PGDATABASE)"
  PGDB="${PGDB:-csms}"
  LOADED="$(compose_cmd exec -T -e PGOPTIONS='-c statement_timeout=30s' postgres \
              psql -X -U postgres -d "$PGDB" -tAc \
              "SELECT count(*) FROM pg_settings WHERE name = 'shared_preload_libraries' AND setting ~ '(^|[, ])pg_stat_statements([, ]|\$)'" \
              2>/dev/null | tr -dc '0-9' || true)"
  if [[ -z "$LOADED" ]]; then
    warn "pg_stat_statements: could not read the server settings of $PGDB — skipped"
    return 0
  fi
  if [[ "$LOADED" != "1" ]]; then
    log "pg_stat_statements: library not preloaded — extension left as it is"
    return 0
  fi
  if ERR="$(compose_cmd exec -T -e PGOPTIONS='-c lock_timeout=5s -c statement_timeout=30s' postgres \
              psql -X -U postgres -d "$PGDB" -tAc \
              'CREATE EXTENSION IF NOT EXISTS pg_stat_statements SCHEMA public' 2>&1 >/dev/null)"; then
    log "pg_stat_statements: extension present in $PGDB"
  else
    warn "pg_stat_statements: could not create the extension in $PGDB — skipped (${ERR%%$'\n'*})"
  fi
}

# ─── Step 10: Hooks ──────────────────────────────────────────────────

run_hook() {
  local NAME="$1"
  for CAND in "$SCRIPT_DIR/hooks/$NAME" "$SCRIPT_DIR/envs/$BRAND_ENV/hooks/$NAME"; do
    if [[ -x "$CAND" ]]; then
      log "hook: ${CAND#$SCRIPT_DIR/}"
      run env WORKDIR="$WORKDIR" BRAND_ENV="$BRAND_ENV" PLATFORM_VERSION="$PLATFORM_VERSION" "$CAND"
    fi
  done
}

# ─── Step 11: Record version (prev + current) ────────────────────────

record_version() {
  [[ $DRY_RUN -eq 1 ]] && return 0
  # Save current as prev, then overwrite current — enables --rollback.
  if [[ -n "$INSTALLED_VERSION" && "$INSTALLED_VERSION" != "$PLATFORM_VERSION" ]]; then
    echo "$INSTALLED_VERSION" > "$WORKDIR/.installed-version.prev"
  fi
  echo "$PLATFORM_VERSION" > "$WORKDIR/.installed-version"
}

# ─── Step 11b: Report postgres config not applied ────────────────────
#
# run_db_migrate never recreates postgres, so a new postgres image (a moved
# tag included) or a changed `-c` setting — PG_MAX_CONNECTIONS in
# workdir/.env, say — stays on paper: compose renders 150, SHOW says 100.
# Compare the running container with the render and say what differs.
# Report only: it never fails the update (a check.sh warning would, via
# verify_update) — applying the change is a deliberate recreate.
# Image (by id: compose pull moves the tag) and command are compared item by
# item, the environment only by variable names — values never reach jq or the
# output; the config-hash label catches whatever else differs. `-c` values
# are printed as they are: keep secrets out of postgres' command line.

report_postgres_drift() {
  local PG_SVC CID WANT HAVE HAVE_HASH WANT_HASH IMG_ENV WANT_IMG LINES L
  # Values are stripped where they are read: the render carries
  # POSTGRES_PASSWORD, an old container every brand secret, and jq gets its
  # input in argv. Environment by name; PG_VERSION is kept, it is no secret.
  local ENV_NAMES='[(. // [])[] | if startswith("PG_VERSION=") then . else split("=")[0] end]'
  PG_SVC="$(filter_present_services postgres)"
  [[ -n "$PG_SVC" ]] || return 0   # external database
  CID="$(compose_cmd ps -aq "$PG_SVC" 2>/dev/null | head -n 1)" || CID=""
  if [[ -z "$CID" ]]; then
    log "postgres: no container — nothing to compare"
    return 0
  fi
  WANT="$(compose_cmd config --format json "$PG_SVC" 2>/dev/null | jq -c --arg s "$PG_SVC" '
    .services[$s] | {image, command, environment: ((.environment // {}) | keys)}' 2>/dev/null)" || WANT=""
  HAVE="$(docker inspect "$CID" 2>/dev/null | jq -c ".[0] | {Image, Config: {
    Image: .Config.Image, Cmd: .Config.Cmd, Env: (.Config.Env | $ENV_NAMES),
    Hash: .Config.Labels[\"com.docker.compose.config-hash\"]}}" 2>/dev/null)" || HAVE=""
  if [[ -z "$WANT" || "$WANT" == "null" || -z "$HAVE" || "$HAVE" == "null" ]]; then
    warn "postgres: could not read the compose render or the container — drift not checked"
    return 0
  fi
  IMG_ENV="$(docker image inspect "$(jq -r '.Image' <<<"$HAVE")" 2>/dev/null \
    | jq -c ".[0].Config.Env | $ENV_NAMES" 2>/dev/null)" || IMG_ENV='[]'
  WANT_IMG="$(docker image inspect "$(jq -r '.image // empty' <<<"$WANT")" 2>/dev/null \
    | jq -c ".[0] | {Id, Env: (.Config.Env | $ENV_NAMES)}" 2>/dev/null)" || WANT_IMG=""
  # One line per difference; "warn " = a setting not applied, "info " = the
  # running server is unaffected. compose config re-escapes `$` as `$$`.
  if ! LINES="$(jq -rn --argjson w "$WANT" --argjson h "$HAVE" \
                  --argjson ienv "${IMG_ENV:-[]}" --argjson wi "${WANT_IMG:-null}" '
    def unesc: gsub("\\$\\$"; "$");
    def kv: map(select(contains("=")) | split("=") as $p
                | {key: $p[0], value: ($p[1:] | join("="))}) | from_entries;
    def ver($e): ($e | map(select(startswith("PG_VERSION=")))[0] // "" | ltrimstr("PG_VERSION="));
    def shown: if . == "" then "(?)" else . end;
    ($w.image // "") as $wimg | ($h.Config.Image // "") as $himg |
    (($w.command // []) | map(unesc)) as $wc | ($h.Config.Cmd // []) as $hc |
    ($wc | kv) as $W | ($hc | kv) as $H |
    (if $wi != null and $wi.Id != $h.Image then
       (ver($h.Config.Env // [])) as $hv | (ver($wi.Env)) as $wv |
       if $hv == $wv and $hv != "" then
         "info image: \($wimg) was rebuilt upstream and pulled (same \($hv)); the container runs the previous build"
       else
         "warn image: running \($himg) \($hv | shown), pulled \($wimg) is \($wv | shown)"
       end
     elif $wimg != $himg then
       if $wi != null then "info image: compose names it \($wimg), the container \($himg) — the same image"
       else "warn image: running \($himg), compose \($wimg) (not pulled here)" end
     else empty end),
    (if ($wc | length) > 0 then
       ([$W, $H] | add | keys[]) as $k | select($W[$k] != $H[$k])
       | "warn \($k): running \($H[$k] // "(default)"), compose \($W[$k] // "(default)")"
     else empty end),
    (if ($wc | length) > 0
        and ($wc | map(select(contains("=") | not))) != ($hc | map(select(contains("=") | not)))
     then "warn command: running \($hc | join(" ")), compose \($wc | join(" "))" else empty end),
    ((($h.Config.Env // []) | map(split("=")[0])) as $he
     | (($ienv | map(split("=")[0])) + ($w.environment // [])) as $known
     | ($he - $known | length) as $extra
     | (($w.environment // []) - $he | length) as $missing
     | if $extra > 0 or $missing > 0 then
         "info environment: \($extra) variable(s) in the container that compose no longer sets, \($missing) not yet in it"
       else empty end)
  ' 2>/dev/null)"; then
    warn "postgres: comparing with compose failed (jq) — drift not checked"
    return 0
  fi
  if [[ -z "$LINES" ]]; then
    # the hash covers the image by name only — a moved tag is caught above
    WANT_HASH="$(compose_cmd config --hash "$PG_SVC" 2>/dev/null | awk '{print $2}')" || WANT_HASH=""
    HAVE_HASH="$(jq -r '.Config.Hash // empty' <<<"$HAVE")" || HAVE_HASH=""
    if [[ -n "$WANT_HASH" && "$WANT_HASH" == "$HAVE_HASH" ]]; then
      log "postgres: running container matches compose"
      return 0
    fi
    LINES="info config-hash differs from compose outside what was compared (environment values, ports, volumes …)"
  fi
  if grep -q '^warn ' <<<"$LINES"; then
    while IFS= read -r L; do
      if [[ "$L" == warn\ * ]]; then warn "postgres: ${L#warn } — NOT applied"; fi
    done <<<"$LINES"
    warn "postgres: update.sh does not recreate the database; to apply, recreate it deliberately — window, dump first, save \`docker logs postgres\`, stop backend and ocpp (README, \"Recreating postgres\")"
  fi
  while IFS= read -r L; do
    if [[ "$L" == info\ * ]]; then
      log "postgres: ${L#info } — the running server is unaffected, but any \`compose up\` without --no-recreate will recreate the database"
    fi
  done <<<"$LINES"
  return 0
}

# ─── Step 6b: Render app env files ───────────────────────────────────
#
# After workdir/{db,frontend} are updated to the new refs, brands may
# need to re-render per-app env files (see install.sh for the contract).
# Typically a no-op on updates unless secrets rotated or a template
# gained new variables.

render_app_env() {
  local RENDER="$SCRIPT_DIR/envs/$BRAND_ENV/render.sh"
  if [[ -x "$RENDER" ]]; then
    log "render app env via envs/$BRAND_ENV/render.sh"
    run env WORKDIR="$WORKDIR" SCRIPT_DIR="$SCRIPT_DIR" BRAND_ENV="$BRAND_ENV" "$RENDER"
  else
    log "no envs/$BRAND_ENV/render.sh — skipping"
  fi
}

# ─── Step 12: Verify ─────────────────────────────────────────────────

verify_update() {
  # ocpp (start_period 30 s), backend (60 s), platform-service were still `starting` when check.sh ran right after
  # the rolling restart → a false "✗ containers" that went green a minute later. Wait here, AFTER record_version and the
  # hooks (an exit 2 above would leave the version file stale), with the readiness rule of check.sh [containers].
  if [[ -n "${RECREATED:-}" ]]; then
    wait_services_healthy "recreated services" "$RECREATED" \
      "the update is applied and recorded, but a recreated service is not ready — check.sh would report it."
  fi
  if [[ -x "$SCRIPT_DIR/check.sh" ]]; then
    # check.sh reads CHECK_LOCAL from workdir/.env itself: a host that cannot reach its own public address
    # (no hairpin NAT) sets it, and the probes go through 127.0.0.1. Without it every update on such a host
    # ends in exit 2 here and never reaches the image cleanup below.
    log "verify via ./check.sh"
    local RC=0
    run "$SCRIPT_DIR/check.sh" || RC=$?
    # 1 = warnings only (low memory, a disk filling up …): the stack works, so the cleanup must still run —
    # a host that warns on every update would otherwise pile up every release's images. main exits 2 after it.
    # Anything else is a failure: stop here and leave the images alone.
    if [[ $RC -eq 1 ]]; then
      warn "check.sh reported warnings — review output above; exit 2 follows the image cleanup"
      VERIFY_WARNED=1
    elif [[ $RC -ne 0 ]]; then
      warn "check.sh reported issues — review output above"
      exit 2
    fi
  else
    warn "check.sh not found — skipping verification"
  fi
}

# ─── Step 13: Cleanup ────────────────────────────────────────────────

prune_images() {
  # `image prune -f` removes only dangling layers; every release left
  # a full set of tagged platform images behind (hundreds of images, tens of
  # GB reclaimable on a long-lived site). Keep the
  # version just installed and the previous one (--rollback brings it back
  # without a pull); remove the platform images of every other version.
  # No -f on rmi: an image a container (even a stopped one) still uses
  # refuses and stays. Brand-built images (nginx, pgbouncer, landing) and
  # tools (loadgen) are not matched.
  local PREV_VER PLATFORM_RE OLD REPOS KEPT=0 REMOVED=0 IMG
  local PRUNE_OLD
  PRUNE_OLD="${PRUNE_OLD_PLATFORM_IMAGES:-$(env_get PRUNE_OLD_PLATFORM_IMAGES)}"
  if [[ "${PRUNE_OLD:-1}" != "1" ]]; then
    log "skip old platform images (PRUNE_OLD_PLATFORM_IMAGES=$PRUNE_OLD)"
  else
    PREV_VER="$(cat "$WORKDIR/.installed-version.prev" 2>/dev/null || true)"
    # dry-run does not record the version, so .prev is still one step behind
    if [[ $DRY_RUN -eq 1 && "$INSTALLED_VERSION" != "$PLATFORM_VERSION" ]]; then
      PREV_VER="$INSTALLED_VERSION"
    fi
    PLATFORM_RE='/csms-(backend|ocpp|db|webapp|driver|pay|auth|ai-service|platform-service|report-service):[0-9]+\.[0-9]+\.[0-9]+'
    # only the repositories THIS stack pulls — another stack on the same host
    # (for example a second brand on a shared host) keeps its images
    REPOS="$(compose_cmd config --images 2>/dev/null | sed 's/@.*//; s/:[^:/]*$//' | sort -u)" \
      || { warn "could not list the images of this stack — old platform images left in place"; return 1; }
    OLD="$(docker images --format '{{.Repository}}:{{.Tag}}' | grep -E "$PLATFORM_RE" \
      | awk -F: -v cur="$PLATFORM_VERSION" -v prev="$PREV_VER" '$NF != cur && $NF != prev' \
      | while read -r IMG; do grep -qxF "${IMG%:*}" <<<"$REPOS" && echo "$IMG"; done || true)"
    if [[ -n "$OLD" ]]; then
      log "remove platform images other than $PLATFORM_VERSION / ${PREV_VER:-—}: $(wc -l <<<"$OLD") candidate(s)"
      while read -r IMG; do
        if [[ $DRY_RUN -eq 1 ]]; then
          echo "[dry-run] docker rmi $IMG"
        elif docker rmi "$IMG" >/dev/null 2>&1; then
          REMOVED=$((REMOVED + 1))
        else
          KEPT=$((KEPT + 1))   # still used by a container (e.g. the exited db-init)
        fi
      done <<<"$OLD"
      [[ $DRY_RUN -eq 1 ]] || log "  removed $REMOVED, kept $KEPT (in use)"
    fi
  fi
  log "docker image prune -f"
  run docker image prune -f
}

# ─── Main ────────────────────────────────────────────────────────────

require_installed

log "Apostol CSMS update — env=$BRAND_ENV installed=$INSTALLED_VERSION\
$([[ $DRY_RUN -eq 1 ]] && echo ' [dry-run]')\
$([[ $ROLLBACK -eq 1 ]] && echo ' [rollback]')\
$([[ $FRONTEND_ONLY -eq 1 ]] && echo ' [frontend-only]')"

pull_brand_repo
resolve_target
diff_compose_and_exit        # exits if --diff-compose
reload_secrets
pull_images
update_sources
render_app_env
run_hook pre-update.sh
rebuild_local
rebuild_payment_test
run_db_migrate
record_patch_baseline
ensure_stat_statements
rolling_restart
run_hook post-update.sh
record_version
report_postgres_drift
verify_update
if [[ $VERIFY_WARNED -eq 1 ]]; then
  prune_images || warn "image cleanup failed"
  warn "update applied: $PLATFORM_VERSION — check.sh reported warnings (exit 2)"
  exit 2
fi
prune_images

log "update complete: $PLATFORM_VERSION"
