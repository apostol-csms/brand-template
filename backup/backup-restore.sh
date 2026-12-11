#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# shellcheck source=backup-common.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/backup-common.sh"

[[ $# == 3 ]] || fail "usage: backup-restore.sh OBJECT_KEY AGE_IDENTITY CHECK_SQL"
backup_config
key=$1
identity=$2
check_sql=$3
validate_key "$key"
[[ -f $identity && -r $identity ]] || fail "identity file unavailable"
[[ -f $check_sql && -r $check_sql && -s $check_sql ]] || fail "provide a non-empty SQL check file"
: "${BACKUP_RESTORE_IMAGE:=postgres:18}"

scratch=$(mktemp -d)
container=
cleanup() {
    local result=$?
    if [[ -n $container ]] && ! docker rm -fv "$container" >/dev/null; then
        printf 'backup: cannot remove restore container %s\n' "$container" >&2
        result=1
    fi
    rm -rf -- "$scratch" || result=1
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

verify_archive "$key" "$scratch/archive.age"
age --decrypt -i "$identity" -o "$scratch/archive.tar" "$scratch/archive.age" || fail "age decryption failed"
[[ $(tar -tf "$scratch/archive.tar") == $'database.dump\nroles.sql' ]] || fail "unexpected archive contents"

# Role grants name the source bootstrap superuser as grantor.
read -r uuid < /proc/sys/kernel/random/uuid
restore_user="restore_${uuid//-/}"
container=$(docker run --pull=never -d --network none --log-driver none \
    -e POSTGRES_USER=postgres -e POSTGRES_DB=postgres -e POSTGRES_HOST_AUTH_METHOD=trust \
    "$BACKUP_RESTORE_IMAGE") || fail "cannot start isolated PostgreSQL"
ready=false
for ((attempt = 0; attempt < 60; attempt++)); do
    if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -d postgres >/dev/null; then
        ready=true
        break
    fi
    sleep 1
done
[[ $ready == true ]] || fail "isolated PostgreSQL did not start"

# Replay errors can contain restored data. Expose only the failed stage.
docker exec "$container" createuser --username=postgres --superuser "$restore_user" >/dev/null 2>&1 ||
    fail "cannot create isolated restore user"
# pg_dumpall pairs each CREATE ROLE with its ALTER ROLE. Skip the single
# bootstrap CREATE and replay its attributes, settings and grants verbatim.
tar -xOf "$scratch/archive.tar" roles.sql |
    awk '
        NR > 1 {
            if ((previous == "CREATE ROLE postgres;" && /^ALTER ROLE postgres WITH /) ||
                (previous == "CREATE ROLE \"postgres\";" && /^ALTER ROLE "postgres" WITH /)) {
                skipped++
            } else {
                print previous
            }
        }
        { previous = $0 }
        END {
            if (NR) print previous
            if (skipped != 1) exit 1
        }
    ' |
    docker exec -i "$container" psql -Xq -v ON_ERROR_STOP=1 -U "$restore_user" -d postgres >/dev/null 2>&1 ||
    fail "role restore failed"
# pg_restore --create replays database metadata, ownership and grants.
tar -xOf "$scratch/archive.tar" database.dump |
    docker exec -i "$container" pg_restore --exit-on-error --create -U "$restore_user" -d postgres >/dev/null 2>&1 ||
    fail "database restore failed"
docker exec -i -e 'PGOPTIONS=-c default_transaction_read_only=on' "$container" \
    psql -X -v ON_ERROR_STOP=1 -U "$restore_user" --dbname="$BACKUP_DATABASE" < "$check_sql" ||
    fail "restore SQL check failed"

docker rm -fv "$container" >/dev/null || fail "cannot remove restore container"
container=
printf 'restore verified key=%s database=%s\n' "$key" "$BACKUP_DATABASE"
