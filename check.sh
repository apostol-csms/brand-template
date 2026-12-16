#!/usr/bin/env bash
#
# check.sh — deployment health verification.
#
# Usage:
#   ./check.sh              # colored text, exit 0/1/2 = green/warn/fail
#   ./check.sh --json       # machine-readable JSON for Datadog/Prometheus
#   ./check.sh --local      # probe via 127.0.0.1 (bypass hairpin NAT)
#
# Checks:
#   [containers]  every compose service has a container, running + healthy
#   [restart]     no long-running container with restart policy "no"
#   [spa_env]     frontend/driver/pay/auth carry no secret-looking variable names
#   [postgres]    pg_isready from inside the container
#   [api]         GET https://cloud.${DOMAIN}/healthz → 200
#   [healthz]     GET http://127.0.0.1/healthz → 200 (balancer path: backend and ocpp are up)
#   [auth]        GET https://auth.${DOMAIN}/login → 200 (sign-in page)
#   [file_headers] /file/ on every host that serves it → nosniff and CSP sandbox
#   [files]       files.<DOMAIN>, where its certificate is: no token → 401, other paths → 404
#   [ocpp]        TCP connect :9220
#   [frontend]    GET https://${DOMAIN}/ → 200 (landing)
#   [tls]         cert expiry ≥ 7 days for a sample of subdomains
#   [renew]       last `certbot renew` pass succeeded; every renewed line
#                 has ≥ 21 days left (warn) / ≥ 7 days (fail)
#   [disk]        filesystem < 85% (warn) / < 90% (fail)
#   [memory]      MemAvailable ≥ 1 GB
#   [version]     workdir/.installed-version matches docker image tag
#
# --local mode: api/auth/frontend probes connect to 127.0.0.1:443 with
# `--resolve <host>:443:127.0.0.1` — Host header and SNI stay correct
# while the TCP connection goes to loopback. The TLS check likewise
# points openssl s_client at 127.0.0.1:443 while keeping -servername.
# Needed on a VPS without hairpin NAT, where the host cannot reach its
# own public IP — common with cheap providers. Off by default; CHECK_LOCAL=1 in
# workdir/.env turns it on for every run.
#
# Exit codes: 0 = all ok, 1 = at least one warn, 2 = at least one fail.

set -uo pipefail

# ─── Globals ─────────────────────────────────────────────────────────

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="$SCRIPT_DIR/workdir"
JSON=0
LOCAL=0
MIN_TLS_DAYS=7
# certbot renews at 30 days left, twice a day: a line still under 21 days
# has missed ~18 passes in a row.
RENEW_OVERDUE_DAYS=21
DISK_WARN_PCT=85
DISK_FAIL_PCT=90
MIN_RAM_MB=1024

# RESULTS[name]="status|details"
declare -A RESULTS
ORDER=()
OVERALL=0   # 0=ok, 1=warn, 2=fail

# ─── Logging ─────────────────────────────────────────────────────────

if [[ -t 1 && $JSON -eq 0 ]]; then
  C_GREEN=$'\033[32m'; C_RED=$'\033[31m'; C_YELLOW=$'\033[33m'; C_RESET=$'\033[0m'
else
  C_GREEN=; C_RED=; C_YELLOW=; C_RESET=
fi

for ARG in "$@"; do
  case "$ARG" in
    --json)   JSON=1 ;;
    --local)  LOCAL=1 ;;
    -h|--help)
      cat <<EOF
Usage: ./check.sh [--json] [--local]
  --json    Emit JSON (one-line, per-check status) instead of colored text.
  --local   Probe via 127.0.0.1 (bypass hairpin NAT). Use on VPS where
            the host can't reach its own public IP from inside.
  Exit:     0 = all ok, 1 = warn, 2 = fail.
EOF
      exit 0 ;;
    *) echo "Unknown arg: $ARG" >&2; exit 2 ;;
  esac
done

# ─── Tracking ────────────────────────────────────────────────────────

record() {
  local NAME="$1" STATUS="$2" DETAILS="${3:-}"
  RESULTS["$NAME"]="$STATUS|$DETAILS"
  ORDER+=("$NAME")
  case "$STATUS" in
    ok)   ;;
    warn) [[ $OVERALL -lt 1 ]] && OVERALL=1 ;;
    fail) OVERALL=2 ;;
  esac
}

# Load workdir/.env WITHOUT `source`.
#
# .env is a data format, not a script, and must not be executed: it holds
# every database role password plus the OAuth2 secrets, and brand artwork
# arrives as an inline `data:image/svg+xml;base64,…` URI whose semicolon
# splits the line into two commands. Parse it line by line, no evaluation.
# Same parser as envs/*/render.sh.
load_env() {
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" != *=* ]] && continue
    key="${line%%=*}"
    val="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    if [[ ${#val} -ge 2 ]]; then
      case "$val" in
        \"*\") val="${val:1:${#val}-2}" ;;
        \'*\') val="${val:1:${#val}-2}" ;;
      esac
    fi
    export "$key=$val"
  done < "$1"
}

# ─── Load env ────────────────────────────────────────────────────────

if [[ ! -f "$WORKDIR/.env" ]]; then
  record bootstrap fail "workdir/.env missing — has install.sh run?"
  OVERALL=2
else
  load_env "$WORKDIR/.env"
fi

# CHECK_LOCAL=1 (also true/yes/on) in workdir/.env is --local for every run, manual or from
# install.sh / update.sh: the setting of a host that cannot reach its own public address.
if [[ $LOCAL -eq 0 ]]; then
  case "${CHECK_LOCAL:-}" in
    1|[Tt][Rr][Uu][Ee]|[Yy][Ee][Ss]|[Oo][Nn]) LOCAL=1 ;;
  esac
fi

DOMAIN="${DOMAIN:-localhost}"
INSTALLED_VERSION="$(cat "$WORKDIR/.installed-version" 2>/dev/null || echo "")"
compose_cmd() { docker compose --env-file "$WORKDIR/.env" "$@"; }

# Resolve helper: in --local mode forces TCP target to 127.0.0.1 while
# keeping Host/SNI = $1 (nginx server-block selection by SNI stays
# correct, the certificate is presented for the FQDN). Caller passes
# a host name, populates global RESOLVE_ARGS as a curl-args array.
RESOLVE_ARGS=()
set_resolve() {
  local HOST="$1"
  RESOLVE_ARGS=()
  if [[ $LOCAL -eq 1 ]]; then
    RESOLVE_ARGS=(
      --resolve "${HOST}:443:127.0.0.1"
      --resolve "${HOST}:80:127.0.0.1"
    )
  fi
}

# ─── Checks ──────────────────────────────────────────────────────────

# One-shot jobs: they exit by design, so "not running" is their normal state
# and "restart: no" is their correct policy. Shared by check_containers and
# check_restart.
ONE_SHOT=" db-init db-migrate "

# The list of what SHOULD run comes from compose, not from `docker ps`.
# Without -a a stopped container simply vanishes from `ps`, and the check used
# to stay green: that is how a stopped frontend/landing/pay went unnoticed while this
# reported "services up".
check_containers() {
  if ! command -v docker >/dev/null 2>&1; then
    record containers fail "docker not found"; return
  fi
  local EXPECTED OUT BAD="" MISSING="" SVC PRESENT COUNT=0
  if ! EXPECTED="$(compose_cmd config --services 2>/dev/null)"; then
    record containers fail "docker compose config failed"; return
  fi
  if ! OUT="$(compose_cmd ps -a --format json 2>/dev/null)"; then
    record containers fail "docker compose ps failed"; return
  fi
  # Recent compose prints one object per line, older versions one array;
  # `jq -s` plus the flatten step reads both.
  PRESENT="$(printf '%s\n' "$OUT" | jq -rs '.[] | if type == "array" then .[] else . end | .Service' 2>/dev/null)"
  while read -r SVC; do
    [[ -z "$SVC" || "$ONE_SHOT" == *" $SVC "* ]] && continue
    COUNT=$((COUNT + 1))
    grep -qxF "$SVC" <<<"$PRESENT" || MISSING+="${MISSING:+ }$SVC"
  done <<<"$EXPECTED"
  # A jq failure must not read as "nothing bad" — that is a false green.
  if ! BAD="$(printf '%s\n' "$OUT" | jq -rs --arg oneshot "$ONE_SHOT" '
    .[] | if type == "array" then .[] else . end
    | .Service as $s
    | select(($oneshot | contains(" " + $s + " ")) | not)
    | select(.State != "running" or (.Health? and .Health != "healthy" and .Health != ""))
    | "\($s)=\(.State)\(if (.Health // "") != "" then "/"+.Health else "" end)"
  ' 2>/dev/null)"; then
    record containers fail "cannot parse docker compose ps"; return
  fi
  BAD="$(tr '\n' ' ' <<<"$BAD")"; BAD="${BAD% }"
  if [[ -n "$BAD" || -n "$MISSING" ]]; then
    record containers fail "${BAD:+not running/healthy: $BAD}${BAD:+${MISSING:+; }}${MISSING:+no container: $MISSING}"
  else
    record containers ok "$COUNT services up (one-shot jobs excluded)"
  fi
}

# Every long-running container must come back after a Docker daemon
# restart or a reboot. An `apt upgrade` that restarts dockerd leaves down every
# container whose restart policy is "no": the frontends stay down and
# cloud. answers 502.
# One-shot jobs (ONE_SHOT above) are exempt: they exit by design.

check_restart() {
  command -v docker >/dev/null 2>&1 || return
  local IDS INFO BAD="" SVC POL
  IDS="$(compose_cmd ps -a -q 2>/dev/null)"
  [[ -z "$IDS" ]] && { record restart warn "no containers found"; return; }
  # `|` as the separator, not a space: `read` trims whitespace, so an empty
  # policy ("frontend ") would otherwise lose its separator and slip through.
  if ! INFO="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}|{{.HostConfig.RestartPolicy.Name}}' $IDS 2>/dev/null)"; then
    record restart warn "docker inspect failed"; return
  fi
  while IFS='|' read -r SVC POL; do
    [[ "$ONE_SHOT" == *" $SVC "* ]] && continue
    [[ "$POL" == "no" || -z "$POL" ]] && BAD+="${BAD:+ }${SVC:-?}"
  done <<<"$INFO"
  if [[ -n "$BAD" ]]; then
    record restart warn "restart policy \"no\" — will not survive a dockerd restart/reboot: $BAD"
  else
    record restart ok "every long-running container has a restart policy"
  fi
}

# A static front must not carry the site's secrets. frontend, driver,
# pay and auth take no env_file in compose; this notices the day someone puts
# it back (or names a secret under `environment:`). Names only — a value is
# never read into the report.
check_spa_env() {
  command -v docker >/dev/null 2>&1 || return
  local SVC ID NAMES BAD="" SEEN=0
  for SVC in frontend driver pay auth; do
    ID="$(compose_cmd ps -a -q "$SVC" 2>/dev/null)"
    [[ -z "$ID" ]] && continue
    docker inspect "$ID" >/dev/null 2>&1 || { BAD+="${BAD:+; }$SVC: cannot inspect"; continue; }
    SEEN=$((SEEN + 1))
    NAMES="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$ID" 2>/dev/null | sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' \
      | grep -E 'PASS|SECRET|TOKEN|(^|_)KEY(_|$)' | tr '\n' ',')"
    [[ -n "$NAMES" ]] && BAD+="${BAD:+; }$SVC: ${NAMES%,}"
  done
  if [[ -n "$BAD" ]]; then
    record spa_env warn "secret-looking variables in a front's environment: $BAD"
  elif [[ $SEEN -eq 0 ]]; then
    record spa_env warn "no frontend/driver/pay/auth container to inspect"
  else
    record spa_env ok "$SEEN of frontend/driver/pay/auth carry no secret-looking variables"
  fi
}

check_postgres() {
  if compose_cmd exec -T postgres pg_isready -U postgres >/dev/null 2>&1; then
    record postgres ok
  else
    record postgres fail "pg_isready failed"
  fi
}

check_api_health() {
  # Bare DOMAIN serves the landing SPA; the API lives on the cloud/cpo/
  # cs/admin subdomains. cloud is the canonical one for health probes.
  local HOST="cloud.${DOMAIN}"
  [[ "$DOMAIN" == "localhost" ]] && HOST="$DOMAIN"
  local URL="https://${HOST}/healthz"
  local CODE
  set_resolve "$HOST"
  CODE="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 \
            "${RESOLVE_ARGS[@]}" "$URL" 2>/dev/null)"
  if [[ "$CODE" == "200" ]]; then
    record api ok "$URL → 200"
  elif [[ "$DOMAIN" == "localhost" ]]; then
    record api warn "$URL → $CODE (expected for dev without DNS)"
  else
    record api fail "$URL → $CODE"
  fi
}

# The load balancer's path on plain :80: 200 only while both the backend and ocpp answer. [api] above sees
# the backend alone, [ocpp] below only an open port, which a hung process keeps. Loopback, so no DNS or
# certificate is involved. 301: the running nginx image predates the location.
check_healthz() {
  local URL="http://127.0.0.1/healthz" CODE
  CODE="$(curl -s -o /dev/null -w '%{http_code}' --noproxy '*' --max-time 10 "$URL" 2>/dev/null)"
  if [[ "$CODE" == "200" ]]; then
    record healthz ok "$URL → 200 (backend and ocpp)"
  elif [[ "$CODE" == "301" ]]; then
    record healthz warn "$URL → 301: the nginx image has no /healthz on :80 — rebuild it"
  elif [[ "$DOMAIN" == "localhost" ]]; then
    record healthz warn "$URL → $CODE"
  else
    record healthz fail "$URL → $CODE (503: backend or ocpp does not answer)"
  fi
}

check_auth() {
  local HOST="auth.${DOMAIN}"
  local URL="https://${HOST}/login"
  local CODE
  set_resolve "$HOST"
  CODE="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 \
            "${RESOLVE_ARGS[@]}" "$URL" 2>/dev/null)"
  if [[ "$CODE" == "200" ]]; then
    record auth ok
  elif [[ "$DOMAIN" == "localhost" ]]; then
    record auth warn "$URL → $CODE"
  else
    record auth fail "$URL → $CODE"
  fi
}

# /file/*: every answer of the file server carries nosniff and a Content-Security-Policy
# (includes/file-headers.conf in the nginx image). A request without a token shows them: the refusal is not a PDF,
# so its policy is the default one. pay. proxies only /file/public/.
check_file_headers() {
  if [[ "$DOMAIN" == "localhost" ]]; then
    record file_headers warn "DOMAIN=localhost — /file/ headers check skipped"
    return
  fi
  local HOST URL HEAD BAD="" N=0
  for HOST in cloud api cpo admin cs ws pay driver; do
    URL="https://${HOST}.${DOMAIN}/file/check-no-token"
    case "$HOST" in pay) URL="https://${HOST}.${DOMAIN}/file/public/check-no-file" ;; esac
    set_resolve "${HOST}.${DOMAIN}"
    HEAD="$(curl -ks -D - -o /dev/null --max-time 5 "${RESOLVE_ARGS[@]}" "$URL" 2>/dev/null | tr -d '\r')"
    N=$((N + 1))
    if [[ -z "$HEAD" ]]; then
      BAD+="${BAD:+, }$HOST (no answer)"
    elif ! grep -qix 'x-content-type-options: nosniff' <<<"$HEAD" \
      || ! grep -qix 'content-security-policy: sandbox' <<<"$HEAD"; then
      BAD+="${BAD:+, }$HOST"
    fi
  done
  if [[ -n "$BAD" ]]; then
    record file_headers fail "/file/ without nosniff or CSP sandbox (nginx image not rebuilt?): $BAD"
  else
    record file_headers ok "/file/ answers with nosniff and CSP sandbox on $N hosts"
  fi
}

# files.<DOMAIN>: the address of stored files, served only where its certificate is on the node.
# There: the certificate covers the name, /file/* without a token is refused, no other path is served.
check_files() {
  if [[ "$DOMAIN" == "localhost" ]]; then
    record files warn "DOMAIN=localhost — files host check skipped"
    return
  fi
  local HOST="files.${DOMAIN}" CERT OUT RC=0 CODE PING HEALTH TRAV HEAD
  CERT="/etc/letsencrypt/live/$HOST/fullchain.pem"
  OUT="$(compose_cmd exec -T nginx sh -c "[ -f '$CERT' ] || exit 3; openssl x509 -in '$CERT' -noout -checkhost '$HOST'" </dev/null 2>&1)" || RC=$?
  if (( RC == 3 )); then
    record files ok "no certificate for $HOST — the host is not configured"
    return
  elif [[ "$OUT" == *"does NOT match certificate"* ]]; then
    record files fail "$CERT does not cover $HOST"
    return
  elif [[ "$OUT" != *"does match certificate"* ]]; then
    record files fail "could not read the certificate of $HOST in nginx (rc=$RC)"
    return
  fi
  set_resolve "$HOST"
  HEAD="$(curl -ks -D - -o /dev/null --max-time 5 "${RESOLVE_ARGS[@]}" "https://$HOST/file/check-no-token" 2>/dev/null | tr -d '\r')"
  CODE="$(awk 'NR==1{print $2}' <<<"$HEAD")"
  # The legacy API is expected to return 404 on files. /healthz also has to
  # return 404 here, including when the edge-wide legacy API guard is enabled.
  PING="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 "${RESOLVE_ARGS[@]}" "https://$HOST/api/v1/ping" 2>/dev/null)"
  HEALTH="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 "${RESOLVE_ARGS[@]}" "https://$HOST/healthz" 2>/dev/null)"
  TRAV="$(curl -ks --path-as-is -o /dev/null -w '%{http_code}' --max-time 5 \
            "${RESOLVE_ARGS[@]}" "https://$HOST/api/../file/check-no-token" 2>/dev/null)"
  if [[ "$CODE" != "401" || "$PING" != "404" || "$HEALTH" != "404" || "$TRAV" != "404" ]]; then
    record files fail "https://$HOST: /file/ without a token → ${CODE:-no answer} (want 401); /api/v1/ping → $PING, /healthz → $HEALTH, a dot-segment path → $TRAV (want 404 for all three). A certificate issued after the start needs nginx recreated"
  elif ! grep -qix 'x-content-type-options: nosniff' <<<"$HEAD" \
    || ! grep -qix 'content-security-policy: sandbox' <<<"$HEAD"; then
    record files fail "https://$HOST: /file/ without nosniff or CSP sandbox"
  else
    record files ok "https://$HOST: /file/ without a token → 401, other paths → 404"
  fi
}

check_ocpp_tcp() {
  if timeout 3 bash -c '</dev/tcp/localhost/9220' 2>/dev/null; then
    record ocpp ok ":9220 reachable"
  else
    record ocpp fail ":9220 unreachable"
  fi
}

check_frontend_landing() {
  local HOST="${DOMAIN}"
  local URL="https://${HOST}/"
  local CODE
  set_resolve "$HOST"
  CODE="$(curl -ks -o /dev/null -w '%{http_code}' --max-time 5 \
            "${RESOLVE_ARGS[@]}" "$URL" 2>/dev/null)"
  if [[ "$CODE" == "200" || "$CODE" == "301" || "$CODE" == "302" || "$CODE" == "307" || "$CODE" == "308" ]]; then
    record frontend ok "landing $URL → $CODE"
  elif [[ "$DOMAIN" == "localhost" ]]; then
    record frontend warn "$URL → $CODE"
  else
    record frontend fail "$URL → $CODE"
  fi
}

check_tls() {
  if [[ "$DOMAIN" == "localhost" ]]; then
    record tls warn "DOMAIN=localhost — TLS check skipped"
    return
  fi
  local HOSTS=("$DOMAIN" "cloud.$DOMAIN" "api.$DOMAIN")
  local MIN_DAYS=999999 HOST_MIN=""
  for H in "${HOSTS[@]}"; do
    # Wrap in `timeout` because openssl s_client has no built-in
    # connection timeout: if :443 silently drops the SYN (firewall,
    # nginx not yet up, DNS pointing elsewhere), the read on
    # /proc/<pid>/fd hangs forever and check.sh never reaches the
    # disk/memory/version checks below. 5 s is more than enough
    # for a TLS handshake on the same host or LAN.
    #
    # In --local mode we connect to 127.0.0.1:443 but keep -servername
    # = $H, so SNI selects the right nginx server-block and the
    # certificate presented matches the FQDN we want to inspect.
    local CONNECT="$H:443"
    [[ $LOCAL -eq 1 ]] && CONNECT="127.0.0.1:443"
    local END
    END="$(timeout 5 openssl s_client -servername "$H" -connect "$CONNECT" \
             </dev/null 2>/dev/null \
           | openssl x509 -noout -enddate 2>/dev/null | cut -d= -f2)"
    [[ -z "$END" ]] && continue
    local END_EPOCH NOW_EPOCH DAYS
    END_EPOCH="$(date -d "$END" +%s 2>/dev/null || echo 0)"
    NOW_EPOCH="$(date +%s)"
    DAYS=$(( (END_EPOCH - NOW_EPOCH) / 86400 ))
    if (( DAYS < MIN_DAYS )); then
      MIN_DAYS=$DAYS; HOST_MIN="$H"
    fi
  done
  if [[ "$MIN_DAYS" == "999999" ]]; then
    record tls fail "could not read any certificate (host unreachable on :443?)"
  elif (( MIN_DAYS < MIN_TLS_DAYS )); then
    record tls fail "$HOST_MIN expires in ${MIN_DAYS}d"
  elif (( MIN_DAYS < 30 )); then
    record tls warn "$HOST_MIN expires in ${MIN_DAYS}d"
  else
    record tls ok "min expiry ${MIN_DAYS}d ($HOST_MIN)"
  fi
}

# A failed renewal no longer stops nginx, so it has to be seen here.
# [tls] probes three public names; this reads every line certbot renews,
# including names nginx does not serve, through `renew-status` in the image.
check_renew() {
  command -v docker >/dev/null 2>&1 || return
  local OUT RC=0
  OUT="$(compose_cmd exec -T nginx renew-status 2>/dev/null)" || RC=$?
  if (( RC == 126 || RC == 127 )); then
    # The brand repo (this script) is pulled before nginx is rebuilt; a
    # --frontend-only update recreates nginx from its old image. Not a
    # renewal fault — and a warn here would turn into update.sh exit 2.
    record renew ok "skipped: nginx image has no renew-status yet"
    return
  elif (( RC != 0 )); then
    record renew warn "renew-status failed (rc=$RC) — is nginx running?"
    return
  fi
  local KIND NAME VAL REST LAST_RC="" LAST_AT="" N=0 MIN=999999 MIN_NAME="" OVERDUE="" EXPIRING="" UNREADABLE=""
  while read -r KIND NAME VAL REST; do
    case "$KIND" in
      last)
        [[ "$NAME" != "none" ]] && { LAST_RC="$NAME"; LAST_AT="$VAL"; } ;;
      line)
        N=$((N + 1))
        if [[ ! "$VAL" =~ ^-?[0-9]+$ ]]; then
          UNREADABLE+="${UNREADABLE:+ }$NAME"
          continue
        fi
        (( VAL < MIN )) && { MIN=$VAL; MIN_NAME="$NAME"; }
        if (( VAL < MIN_TLS_DAYS )); then
          EXPIRING+="${EXPIRING:+ }$NAME(${VAL}d)"
        elif (( VAL < RENEW_OVERDUE_DAYS )); then
          OVERDUE+="${OVERDUE:+ }$NAME(${VAL}d)"
        fi ;;
    esac
  done <<<"$OUT"
  local LAST="no completed pass yet"
  [[ -n "$LAST_RC" ]] && LAST="last pass rc=$LAST_RC at $LAST_AT"
  local MORE="${OVERDUE:+; overdue: $OVERDUE}${UNREADABLE:+; no certificate in live/: $UNREADABLE}"
  if [[ -n "$EXPIRING" ]]; then
    record renew fail "expiring (< ${MIN_TLS_DAYS}d): $EXPIRING${MORE}; $LAST"
  elif [[ -n "$LAST_RC" && "$LAST_RC" != "0" ]]; then
    record renew warn "certbot renew failed ($LAST)${MORE} — docker exec nginx renew-status"
  elif [[ -n "$OVERDUE" || -n "$UNREADABLE" ]]; then
    record renew warn "${OVERDUE:+overdue (< ${RENEW_OVERDUE_DAYS}d): $OVERDUE; }${UNREADABLE:+no certificate in live/: $UNREADABLE; }$LAST"
  elif (( N == 0 )); then
    record renew warn "no renewal lines (renewal/*.conf) — certificates are not renewed; $LAST"
  else
    record renew ok "$N lines, min ${MIN}d ($MIN_NAME); $LAST"
  fi
}

check_disk() {
  local PCT
  PCT="$(df --output=pcent "$SCRIPT_DIR" | tail -1 | tr -d ' %')"
  if [[ "$PCT" -ge $DISK_FAIL_PCT ]]; then
    record disk fail "${PCT}% used"
  elif [[ "$PCT" -ge $DISK_WARN_PCT ]]; then
    record disk warn "${PCT}% used"
  else
    record disk ok "${PCT}% used"
  fi
}

check_memory() {
  local MB
  MB="$(awk '/MemAvailable:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"
  if [[ "$MB" -lt "$MIN_RAM_MB" ]]; then
    record memory warn "MemAvailable ${MB} MB < ${MIN_RAM_MB} MB"
  else
    record memory ok "${MB} MB available"
  fi
}

check_version_match() {
  [[ -z "$INSTALLED_VERSION" ]] && { record version warn "workdir/.installed-version unset"; return; }
  # Inspect running backend image tag.
  local TAG
  TAG="$(compose_cmd ps backend --format json 2>/dev/null | jq -r '.Image' 2>/dev/null | awk -F: '{print $NF}')"
  if [[ -z "$TAG" || "$TAG" == "null" ]]; then
    record version warn "could not read backend image tag"
  elif [[ "$TAG" == "$INSTALLED_VERSION" ]]; then
    record version ok "$TAG"
  else
    record version warn "backend image :$TAG != .installed-version $INSTALLED_VERSION"
  fi
}

check_devmode() {
  # Режим разработки объявляет себя НАЛИЧИЕМ ФАЙЛА, а не тем, что запущено.
  # check_version_match смотрит на тег работающего контейнера и слеп ровно
  # тогда, когда важнее всего: override положен, а пересоздание сервиса не
  # прошло — площадка на пиновом образе, файл лежит, следующий update.sh
  # упрётся в него. Причина режима — файл; сторожим причину.
  local F
  for F in docker-compose.override.yaml docker-compose.override.yml; do
    if [[ -f "$SCRIPT_DIR/$F" ]]; then
      record devmode warn "$F на площадке — режим разработки; update.sh не пройдёт"
      return
    fi
  done
  record devmode ok "override отсутствует"
}

check_patches() {
  # Дрейф SQL: патч, накатанный на площадку руками с рабочей машины, попадает
  # в db.patch_log, но не в образ. Сравнивать db.patch_log с деревом рабочей
  # копии нельзя — она у каждого своя. Поэтому сравниваем с отметкой, которую
  # update.sh снимает СРАЗУ ПОСЛЕ успешного db-migrate: всё, что появилось в
  # журнале после неё, применено в обход конвейера и ждёт релиза.
  #
  # warn, не fail: «стенд впереди» — нормальное состояние стенда, а не отказ.
  local BASE CUR PGDB
  BASE="$(cat "$WORKDIR/.patch-count" 2>/dev/null)"
  if [[ -z "$BASE" ]]; then
    record patches ok "отметка не снята (появится после первого update.sh)"
    return
  fi
  PGDB="$(sed -n 's/^PGDATABASE=//p' "$WORKDIR/.env" | tail -1 | sed -e 's/^"//' -e 's/"$//')"
  CUR="$(compose_cmd exec -T postgres psql -U postgres -d "${PGDB:-csms}" \
           -tAc 'SELECT count(*) FROM db.patch_log' 2>/dev/null | tr -dc '0-9')"
  if [[ -z "$CUR" ]]; then
    record patches warn "не удалось прочитать db.patch_log"
  elif (( CUR > BASE )); then
    record patches warn "$((CUR - BASE)) патч(ей) применены вне конвейера — ждут релиза"
  elif (( CUR < BASE )); then
    record patches warn "патчей меньше отметки ($CUR < $BASE) — база переустановлена?"
  else
    record patches ok "$CUR, совпадает с отметкой"
  fi
}

# ─── Run all ─────────────────────────────────────────────────────────

if [[ -f "$WORKDIR/.env" ]]; then
  check_containers
  check_restart
  check_spa_env
  check_postgres
  check_api_health
  check_healthz
  check_auth
  check_file_headers
  check_files
  check_ocpp_tcp
  check_frontend_landing
  check_tls
  check_renew
  check_disk
  check_memory
  check_version_match
  check_patches
  check_devmode
fi

# ─── Render ──────────────────────────────────────────────────────────

if [[ $JSON -eq 1 ]]; then
  printf '{"overall":"%s","checks":{' \
    "$(case $OVERALL in 0) echo ok;; 1) echo warn;; 2) echo fail;; esac)"
  local_sep=""
  for NAME in "${ORDER[@]}"; do
    IFS='|' read -r STATUS DETAILS <<<"${RESULTS[$NAME]}"
    # shellcheck disable=SC2001
    DETAILS_ESC="$(printf '%s' "$DETAILS" | sed 's/"/\\"/g')"
    printf '%s"%s":{"status":"%s","details":"%s"}' \
      "$local_sep" "$NAME" "$STATUS" "$DETAILS_ESC"
    local_sep=","
  done
  printf '}}\n'
else
  printf '%s\n' "─── Apostol CSMS health check ───────────────────────"
  for NAME in "${ORDER[@]}"; do
    IFS='|' read -r STATUS DETAILS <<<"${RESULTS[$NAME]}"
    case "$STATUS" in
      ok)   COLOR=$C_GREEN ; BADGE="✓" ;;
      warn) COLOR=$C_YELLOW; BADGE="!" ;;
      fail) COLOR=$C_RED   ; BADGE="✗" ;;
    esac
    printf '  %s%s%s %-12s %s\n' "$COLOR" "$BADGE" "$C_RESET" "$NAME" "$DETAILS"
  done
  printf '─────────────────────────────────────────────────────\n'
  case $OVERALL in
    0) printf '%sall green%s (exit 0)\n' "$C_GREEN" "$C_RESET" ;;
    1) printf '%swarnings present%s (exit 1)\n' "$C_YELLOW" "$C_RESET" ;;
    2) printf '%sfailures present%s (exit 2)\n' "$C_RED" "$C_RESET" ;;
  esac
fi

exit $OVERALL
