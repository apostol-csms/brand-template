#!/bin/bash

set -e

# Trusted edge in front of the node (customer load balancer that SNATs
# inbound traffic): restore the real client IP for the two-layer
# /yookassa/callback YooKassa-IP allowlist (nginx allow/deny + the DB-layer
# re-check via X-Real-IP). Two modes, both opt-in, EMPTY BY DEFAULT —
# directly attached brands keep $remote_addr as the client IP:
#   NGINX_PROXY_PROTOCOL=on   L4 edge with PROXY protocol (TLS passthrough):
#                             the public 443 listener requires the PROXY
#                             header (real_ip_header proxy_protocol).
#   NGINX_REAL_IP_TRUSTED     Space-separated CIDRs of the edge whose header
#                             is trusted — and nothing else.
# For an XFF (L7) edge: the edge must OVERWRITE X-Forwarded-For — an
# appending edge leaves the allowlist spoofable via a client-supplied XFF.

export NGINX_PROXY_PROTO_OPTS=""
REAL_IP_RECURSIVE="real_ip_recursive on;"
REAL_IP_HEADER="X-Forwarded-For"
if [ "${NGINX_PROXY_PROTOCOL:-}" = "on" ]; then
  # PROXY protocol edge (e.g. cloud.ru L4 LB with TLS passthrough): the
  # public 443 listener requires the PROXY header and nginx restores the
  # real client IP from it, preferring it over any client-supplied
  # X-Forwarded-For value. Cutover is one action on the LB side; the gap
  # until then is a short, accepted outage (testing stands).
  NGINX_PROXY_PROTO_OPTS=" proxy_protocol"
  REAL_IP_RECURSIVE=""
  REAL_IP_HEADER="proxy_protocol"
fi
# workdir/.env is also bash-sourced in places: the value may arrive quoted.
NGINX_REAL_IP_TRUSTED="${NGINX_REAL_IP_TRUSTED//[\"\']}"
REAL_IP_CONF=/etc/nginx/conf.d/real-ip.conf
if [ -n "$NGINX_REAL_IP_TRUSTED" ]; then
  {
    echo "real_ip_header $REAL_IP_HEADER;"
    [ -n "$REAL_IP_RECURSIVE" ] && echo "$REAL_IP_RECURSIVE"
    for cidr in $NGINX_REAL_IP_TRUSTED; do
      echo "set_real_ip_from $cidr;"
    done
  } > "$REAL_IP_CONF"
else
  : > "$REAL_IP_CONF"
fi

# The stations' upstream group. CS_NODES: comma-separated host:port of the cs nodes (one per compose
# service / VM); empty = one node `ocpp:9220`, the same as the fixed address before. least_conn: a station socket
# lives for days, so connections are counted, not rotated. A node that fails to connect is skipped for 5 s
# (max_fails=1 fail_timeout=5s; ignored with a single node): with max_fails=0 a silently dead VM has 0 connections,
# least_conn keeps choosing it and every second station waits out proxy_connect_timeout (70 s) — measured in the
# review. `resolve` follows the resolver of nginx.conf (valid=5s), so a recreated node is picked up without a reload.
# No ip_hash, no affinity: the socket owner claims the command, any node may hold any station.
CS_NODES="${CS_NODES//[\"\']}"
CS_NODES="${CS_NODES:-ocpp:9220}"
{
  echo "upstream cs_nodes {"
  echo "    zone cs_nodes 64k;"
  echo "    least_conn;"
  n=0
  set -f   # no globbing of a stray `*` in the list
  for node in ${CS_NODES//,/ }; do
    if ! [[ "$node" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:([0-9]{1,5})$ ]] || (( 10#${BASH_REMATCH[1]} < 1 || 10#${BASH_REMATCH[1]} > 65535 )); then
      echo "edge: CS_NODES: '$node' is not host:port (port 1-65535) — refusing to start (a station upstream must not be guessed)" >&2
      exit 1
    fi
    echo "    server $node resolve max_fails=1 fail_timeout=5s;"
    n=$((n+1))
  done
  set +f
  if (( n == 0 )); then
    echo "edge: CS_NODES='$CS_NODES' names no node — refusing to start" >&2
    exit 1
  fi
  echo "}"
} > /etc/nginx/conf.d/cs-nodes.conf

# Render default.conf from template. envsubst whitelists $DOMAIN, $ALT_DOMAIN (where present) and $NGINX_PROXY_PROTO_OPTS so unrelated `$variable` strings survive untouched.
export DOMAIN="${DOMAIN:-localhost}"
envsubst '$DOMAIN $NGINX_PROXY_PROTO_OPTS' \
  < /etc/nginx/conf.d/default.conf.template \
  > /etc/nginx/conf.d/default.conf

# files.<DOMAIN>: the address of stored files. Only with its certificate on the node — a
# deployment that has not issued one keeps starting (nginx refuses a missing file).
if [ -f "/etc/letsencrypt/live/files.${DOMAIN}/fullchain.pem" ] && [ -f "/etc/letsencrypt/live/files.${DOMAIN}/privkey.pem" ]; then
  envsubst '$DOMAIN $NGINX_PROXY_PROTO_OPTS' \
    < /etc/nginx/conf.d/files.conf.template \
    >> /etc/nginx/conf.d/default.conf
else
  echo "edge: no certificate for files.${DOMAIN} — the host is not served" >&2
fi

# The RSA pair next to ECDSA on the stations' hosts, when issued.
/usr/local/bin/tls-rsa

# Swagger UI on /docs/: the documents and the OAuth2 client of THIS deployment.
# The image carries templates (see Dockerfile, brands/_lib/mk-openapi.py); the client is
# web-<DOMAIN> and the scope is https://cloud.<DOMAIN> (the host of /docs/), both listed for the `web` client of the
# backend OAuth2 configuration. The whitelist keeps every other `$` of the documents untouched.
# A bad value must never stop the edge (stations and the API go through this nginx):
# /docs/ simply stays without its documents and says why.
export OAUTH_AUTHORIZATION_URL="https://auth.${DOMAIN}/oauth2/authorize"
export OAUTH_CLIENT_ID="web-${DOMAIN}"
export OAUTH_SCOPE="https://cloud.${DOMAIN}"
if [[ "$DOMAIN" =~ ^[A-Za-z0-9.-]+$ ]]; then
  for t in api.yaml api-v2.yaml oauth-config.js; do
    envsubst '$OAUTH_CLIENT_ID $OAUTH_SCOPE $OAUTH_AUTHORIZATION_URL' < "/etc/nginx/docs.d/$t.template" > "/var/www/docs/$t"
  done
else
  echo "entrypoint: DOMAIN has unexpected characters; /docs/ is left without its documents" >&2
fi

# Start nginx
/usr/sbin/nginx -g 'daemon off;' &
NGINX_PID=$!
BG_PID=

# Stop. This script is PID 1, and PID 1 has no default action for SIGTERM: with no handler
# `docker stop` waited its 10 s and killed the container (exit 137), cutting every station's wss
# hard. Now the signal reaches nginx as SIGQUIT (graceful: no new connections, workers finish);
# a proxied WebSocket (proxy_read_timeout 86400) would hold its worker for a day, so after 5 s the
# handler escalates to SIGTERM (fast shutdown) and the container exits 0 in about 5 s. Not done with
# `worker_shutdown_timeout` in nginx.conf: that also applies to `nginx -s reload` (certbot deploy
# hook, tls-rsa) and would cut every station's wss at each certificate renewal.
stop_edge() {
  trap '' TERM INT QUIT
  kill -QUIT "$NGINX_PID" 2>/dev/null || true
  if [ -n "$BG_PID" ]; then kill "$BG_PID" 2>/dev/null || true; fi
  ( sleep 5; kill -TERM "$NGINX_PID" 2>/dev/null ) &
  WATCHDOG_PID=$!
  wait "$NGINX_PID" 2>/dev/null || true
  kill "$WATCHDOG_PID" 2>/dev/null || true
  if [ -n "$BG_PID" ]; then wait "$BG_PID" 2>/dev/null || true; fi
  exit 0
}
trap stop_edge TERM INT QUIT

# Nginx is a child of this script. If it dies on its own (OOM kill, a failed master, a bad
# reload) while PID 1 keeps looping, the container stays `running` with no edge, no health and no
# restart (`restart: unless-stopped` fires only when PID 1 exits). edge_wait <pid> waits for the
# background job <pid> OR for nginx, whichever ends first: its status goes to WAIT_RC; when it was
# nginx, PID 1 exits non-zero and the restart policy brings the edge back. A `docker stop` never
# gets here: stop_edge exits 0 first.
edge_wait() {
  local done_pid=
  WAIT_RC=0
  wait -n -p done_pid "$NGINX_PID" "$1" || WAIT_RC=$?
  if [ "$done_pid" = "$NGINX_PID" ]; then
    kill "$1" 2>/dev/null || true
    [ "$WAIT_RC" -ne 0 ] || WAIT_RC=1
    echo "edge: nginx exited on its own (rc=$WAIT_RC) — leaving so that the restart policy recreates the edge" >&2
    exit "$WAIT_RC"
  fi
}

# Certificate renewal over webroot. Plain-HTTP /.well-known/acme-
# challenge/ is served by the ACME-safe :80 server block — no standalone
# conflict with the running nginx, no downtime.
#
# --webroot + --webroot-path force webroot regardless of how the
# certificate was originally obtained (--standalone, --nginx, --webroot —
# any of them).
# --installer null disables the installer step: certificates migrated
#   from the old server carry `installer = nginx` in renewal/*.conf, and
#   without this flag certbot would run the nginx plugin installer after a
#   successful renewal and clobber our hand-written default.conf. The
#   --deploy-hook "nginx -s reload" takes its place.
# --non-interactive — never hang on a prompt.
# --deploy-hook — reload nginx ONLY when a certificate actually renewed,
#   not every 12 hours for nothing.
# --no-random-sleep-on-renew — deterministic timing, easier to spot in
#   the logs.
#
# One failed line must not take the edge down. `certbot renew` exits
# 1 when any lineage fails (ACME unreachable, a name whose DNS left this
# host), and under `set -e` that ended this script — PID 1 — and with it
# nginx and the stations' wss, in a restart loop. The failure is now one
# plain log line, nginx keeps serving the certificates it has, and the
# outcome of every pass lands in $RENEW_STATUS for `renew-status` and
# check.sh [renew].
RENEW_STATUS=/run/certbot-renew.status
rm -f "$RENEW_STATUS"   # /run survives `docker restart`: no stale outcome
while true; do
  rc=0
  certbot renew \
    --webroot --webroot-path /var/www/certbot \
    --installer null \
    --non-interactive \
    --deploy-hook "nginx -s reload" \
    --no-random-sleep-on-renew &
  BG_PID=$!
  edge_wait "$BG_PID"
  rc=$WAIT_RC
  echo "$rc $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$RENEW_STATUS"
  if [ "$rc" -ne 0 ]; then
    echo "certbot-renew: FAILED rc=$rc — at least one certificate line did not renew; nginx keeps serving the current certificates. Lines and days left: docker exec nginx renew-status; details (incl. \"Another instance of Certbot\" when a manual certbot ran at the same time): /var/log/letsencrypt/letsencrypt.log" >&2
  fi
  # The plain-text access log read by the metrics agent: keep one older generation, then reopen.
  if [ -s /var/log/nginx/main_access.text.log ]; then
    if mv -f /var/log/nginx/main_access.text.log /var/log/nginx/main_access.text.log.1; then
      nginx -s reopen || echo "log-rotate: nginx -s reopen failed" >&2
    else
      echo "log-rotate: mv of main_access.text.log failed (rc=$?)" >&2
    fi
  fi
  sleep 12h &
  BG_PID=$!
  edge_wait "$BG_PID"
done
