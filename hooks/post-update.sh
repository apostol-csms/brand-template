#!/usr/bin/env bash
# hooks/post-update.sh
#
# Called by update.sh AFTER the rolling restart, BEFORE check.sh.
# Use for:
#   - Disabling the maintenance banner
#   - Re-enabling external webhooks paused in pre-update
#   - Running version-specific data fix-ups (e.g., one-time scripts
#     documented in MIGRATION.md)
#   - Sending "update complete" notifications
#
# Env vars available:
#   WORKDIR           absolute path to workdir/
#   BRAND_ENV         dev | stage | prod
#   PLATFORM_VERSION  newly installed version
#
# Per-env override: envs/<env>/hooks/post-update.sh runs in addition.

set -euo pipefail

# Object storage settings into the registry (CONFIG\S3), when workdir/.env sets
# the S3_* keys. Last and non-fatal: no running service depends on it.
bash "$(dirname "${BASH_SOURCE[0]}")/../tools/s3-config.sh" \
  || echo "WARN: object storage settings not written; rerun tools/s3-config.sh" >&2

exit 0
