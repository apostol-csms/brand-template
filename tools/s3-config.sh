#!/usr/bin/env bash
# tools/s3-config.sh — write the object storage settings of the deployment into
# the registry (CONFIG\S3: Endpoint, Region, AccessKey, SecretKey), where the
# file subsystem of the database reads them.
#
#   WORKDIR=$PWD/workdir bash tools/s3-config.sh
#
# Called by hooks/post-install.sh and hooks/post-update.sh; safe to run by hand
# and to repeat. All values come from workdir/.env:
#   S3_ENDPOINT    https://<host> or https://<host>/<bucket> (path-style)
#   S3_BUCKET      appended to an endpoint that does not name the bucket
#   S3_REGION      us-east-1 when empty
#   S3_ACCESS_KEY, S3_SECRET_KEY
# Neither key set: nothing to do, the registry is left as it is (removing the
# keys from workdir/.env does not switch the storage off). With the keys set every
# update writes them again: rotate a key in .secrets/<env>.env, a value changed only
# in the registry is overwritten. Anything partial or malformed is an error and writes nothing.
# The keys reach psql on stdin only, never on a command line, and are not printed.

set -euo pipefail
set +x

: "${WORKDIR:?WORKDIR required}"
WORKDIR="$(cd "$WORKDIR" && pwd)"
cd "$(dirname "${BASH_SOURCE[0]}")/.."

env_last() { # <name>
  local v
  v="$({ grep -E "^$1=" "$WORKDIR/.env" || true; } | tail -1 | cut -d= -f2-)"
  v="${v%$'\r'}"
  case "$v" in
    \"*\") v="${v:1:${#v}-2}" ;;
    \'*\') v="${v:1:${#v}-2}" ;;
  esac
  printf '%s' "$v"
}

bad() { echo "[s3-config] ERROR: $1" >&2; exit 1; }
[[ -r "$WORKDIR/.env" ]] || bad "$WORKDIR/.env is not readable"

ENDPOINT="$(env_last S3_ENDPOINT)"
BUCKET="$(env_last S3_BUCKET)"
REGION="$(env_last S3_REGION)"
ACCESS="$(env_last S3_ACCESS_KEY)"
SECRET="$(env_last S3_SECRET_KEY)"
PGDB="$(env_last PGDATABASE)"; PGDB="${PGDB:-csms}"

if [[ -z "$ACCESS$SECRET" ]]; then
  echo "[s3-config] S3_ACCESS_KEY / S3_SECRET_KEY not set — skipped"
  exit 0
fi

ENDPOINT="${ENDPOINT%/}"
if [[ -n "$BUCKET" && "$ENDPOINT" =~ ^https://[^/]+$ ]]; then
  ENDPOINT="$ENDPOINT/$BUCKET"
fi
REGION="${REGION:-us-east-1}"
[[ "$ENDPOINT" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[a-z0-9][a-z0-9.-]+$ ]] \
  || bad "S3_ENDPOINT must be https://<host>/<bucket>, or https://<host> with S3_BUCKET"
[[ -z "$BUCKET" || "${ENDPOINT##*/}" == "$BUCKET" ]] || bad "S3_ENDPOINT and S3_BUCKET name different buckets"
[[ "$REGION" =~ ^[a-z0-9-]+$ ]] || bad "S3_REGION is malformed"
[[ "$ACCESS" =~ ^[A-Za-z0-9+/=:._-]+$ ]] || bad "S3_ACCESS_KEY is empty or has unsupported characters"
[[ "$SECRET" =~ ^[A-Za-z0-9+/=:._-]+$ ]] || bad "S3_SECRET_KEY is empty or has unsupported characters"

# printf is a shell builtin: the values never appear in a process list.
# log_min_error_statement: a failed statement must not leave the keys in the server log.
OUT="$({
  printf "\\\\set endpoint '%s'\n" "$ENDPOINT"
  printf "\\\\set region '%s'\n" "$REGION"
  printf "\\\\set access '%s'\n" "$ACCESS"
  printf "\\\\set secret '%s'\n" "$SECRET"
  cat <<'SQL'
\o /dev/null
SET log_min_error_statement = panic;
SET log_statement = 'none';
SET log_min_duration_statement = -1;
SET search_path = kernel, public;
BEGIN;
SELECT RegSetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Endpoint', :'endpoint');
SELECT RegSetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Region', :'region');
SELECT RegSetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'AccessKey', :'access');
SELECT RegSetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'SecretKey', :'secret');
COMMIT;
\o
SELECT 'stored='
    || (RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Endpoint') IS NOT DISTINCT FROM :'endpoint'
    AND RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Region') IS NOT DISTINCT FROM :'region'
    AND RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'AccessKey') IS NOT DISTINCT FROM :'access'
    AND RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'SecretKey') IS NOT DISTINCT FROM :'secret');
SQL
} | docker compose --env-file "$WORKDIR/.env" exec -T postgres \
      psql -U postgres -d "$PGDB" -X -v ON_ERROR_STOP=1 -v VERBOSITY=terse -v SHOW_CONTEXT=never -qtA)" \
  || bad "psql failed (connection or SQL), see its message above"
grep -qx 'stored=true' <<< "$OUT" || bad "the registry does not hold the values after the write"

echo "[s3-config] registry CONFIG\\S3 = $ENDPOINT ($REGION), keys set"
