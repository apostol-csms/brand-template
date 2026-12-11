#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# shellcheck source=backup-common.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/backup-common.sh"

[[ $# == 0 ]] || fail "usage: backup.sh (configuration via environment)"
backup_config
: "${BACKUP_AGE_RECIPIENT:?Set BACKUP_AGE_RECIPIENT}"
: "${BACKUP_LOCK_DIR:?Set BACKUP_LOCK_DIR to a private directory}"
: "${BACKUP_PG_CONTAINER:=postgres}"
[[ $BACKUP_AGE_RECIPIENT =~ ^age1[a-z0-9]{58}$ ]] || fail "expected one native age public recipient"

anchor=${BACKUP_KEEP_KEY:-}
if [[ -n $anchor ]]; then
    validate_key "$anchor"
fi

exec 9>"$BACKUP_LOCK_DIR/backup.lock"
flock -n 9 || fail "another backup is running"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Use the direct local PostgreSQL socket and the client from the running image.
pg() {
    docker exec -u postgres "$BACKUP_PG_CONTAINER" env -u PGHOST -u PGHOSTADDR -u PGPORT -u PGSERVICE "$@"
}

stamp=$(date -u +%Y%m%dT%H%M%S.%NZ)
pg pg_dump --no-password --username=postgres --dbname="$BACKUP_DATABASE" --format=custom \
    --lock-wait-timeout=30s > "$scratch/database.dump" || fail "pg_dump failed"
pg pg_dumpall --no-password --username=postgres --database="$BACKUP_DATABASE" --roles-only \
    --no-role-passwords > "$scratch/roles.sql" || fail "role export failed"
tar -C "$scratch" -cf - database.dump roles.sql | age -r "$BACKUP_AGE_RECIPIENT" -o "$scratch/archive.age" ||
    fail "archive encryption failed"
rm -- "$scratch/database.dump" "$scratch/roles.sql"

digest=$(archive_digest < "$scratch/archive.age")
size=$(stat -c %s "$scratch/archive.age")
key="$prefix$stamp-$digest.tar.age"
storage s3 cp --only-show-errors "$scratch/archive.age" "s3://$S3_BUCKET/$key" ||
    fail "S3 upload failed for $key"
verify_archive "$key" -
printf 'backup verified key=%s bytes=%s sha256=%s\n' "$key" "$size" "$digest"

if [[ -z $anchor ]]; then
    printf 'retention skipped (no restore-verified BACKUP_KEEP_KEY)\n'
    exit 0
fi

# Never prune before the new upload and the last successful restore's object
# are both readable and byte-for-byte intact. Retain that object regardless of age.
verify_archive "$anchor" -
storage s3api list-objects-v2 --bucket "$S3_BUCKET" --prefix "$prefix" \
    --output json > "$scratch/list.json" || fail "S3 listing failed"
python3 - "$scratch/list.json" "$prefix" "$archive_name_pattern" "$key" "$anchor" > "$scratch/delete" <<'PY'
import datetime
import json
import re
import sys

listing, prefix, pattern, current, anchor = sys.argv[1:]
with open(listing, encoding="utf-8") as stream:
    response = json.load(stream)
if response.get("IsTruncated") or response.get("NextToken"):
    sys.exit("backup: incomplete S3 listing, retention aborted")

archives = set()
for entry in response.get("Contents", []):
    key = entry["Key"]
    if key.startswith(prefix) and re.fullmatch(pattern, key[len(prefix):], re.ASCII):
        datetime.datetime.strptime(key[len(prefix):][:8], "%Y%m%d")
        archives.add(key)

if current not in archives or anchor not in archives:
    sys.exit("backup: verified objects missing from S3 listing, retention aborted")

# Archive names start with a fixed-width UTC timestamp. The verified restore
# archive has its own slot, independent of its timestamp.
latest = sorted(archives - {anchor}, reverse=True)
if current != anchor and current not in latest[:3]:
    sys.exit("backup: current upload is older than the retention window, retention aborted")

for key in latest[3:]:
    print(key)
PY

while IFS= read -r expired; do
    storage s3api delete-object --bucket "$S3_BUCKET" --key "$expired" >/dev/null ||
        fail "S3 rotation failed for $expired"
    printf 'backup expired key=%s\n' "$expired"
done < "$scratch/delete"
printf 'retention complete protected=%s\n' "$anchor"
