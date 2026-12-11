#!/usr/bin/env bash
# Shared configuration and storage operations for the logical backup scripts.

fail() {
    printf 'backup: %s\n' "$*" >&2
    exit 1
}

backup_config() {
    : "${BACKUP_SITE:?Set BACKUP_SITE}"
    : "${BACKUP_DATABASE:?Set BACKUP_DATABASE}"
    : "${S3_ENDPOINT:?Set S3_ENDPOINT}"
    : "${S3_BUCKET:?Set S3_BUCKET}"
    : "${S3_REGION:?Set S3_REGION}"
    : "${AWS_ACCESS_KEY_ID:?Set AWS_ACCESS_KEY_ID}"
    : "${AWS_SECRET_ACCESS_KEY:?Set AWS_SECRET_ACCESS_KEY}"
    [[ $BACKUP_SITE =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid BACKUP_SITE"
    [[ $BACKUP_DATABASE =~ ^[a-zA-Z_][a-zA-Z_0-9-]*$ ]] || fail "invalid BACKUP_DATABASE"
    case "$BACKUP_DATABASE" in postgres|template0|template1) fail "select an application database";; esac
    [[ $S3_BUCKET =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || fail "invalid S3_BUCKET"
    [[ $S3_ENDPOINT =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?$ ||
       $S3_ENDPOINT =~ ^http://127\.0\.0\.1:[0-9]+$ ]] || fail "S3 endpoint must use HTTPS, except local rehearsal"

    export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
    export AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null
    export AWS_PAGER= AWS_EC2_METADATA_DISABLED=true
    export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
    prefix="pg-logical-v1/$BACKUP_SITE/$BACKUP_DATABASE/"
    archive_name_pattern='[0-9]{8}T[0-9]{6}\.[0-9]{9}Z-[0-9a-f]{64}\.tar\.age'
}

storage() {
    aws --endpoint-url "$S3_ENDPOINT" --region "$S3_REGION" "$@"
}

validate_key() {
    [[ $1 == "$prefix"* && ${1#"$prefix"} =~ ^$archive_name_pattern$ ]] ||
        fail "archive key must be in $prefix and have a timestamp and SHA-256"
}

archive_digest() {
    local line
    line=$(sha256sum) || return
    printf '%s\n' "${line%% *}"
}

verify_archive() {
    local key=$1 destination=$2 actual expected
    expected=${key##*-}
    expected=${expected%.tar.age}
    if [[ $destination == - ]]; then
        actual=$(storage s3 cp --only-show-errors "s3://$S3_BUCKET/$key" - | archive_digest) ||
            fail "S3 readback failed for $key"
    else
        storage s3 cp --only-show-errors "s3://$S3_BUCKET/$key" "$destination" ||
            fail "S3 download failed for $key"
        actual=$(archive_digest < "$destination") || fail "cannot hash downloaded archive"
    fi
    [[ $actual == "$expected" ]] || fail "SHA-256 mismatch for $key"
}
