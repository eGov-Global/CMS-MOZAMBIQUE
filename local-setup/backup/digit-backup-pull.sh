#!/usr/bin/env bash
# Nightly pull of one DIGIT server into restic, through the bastion's on-demand VPN.
set -euo pipefail

# Usage: digit-backup-pull <server>   (a Host in /root/.ssh/config, e.g. remote-backup)
SERVER="${1:?usage: digit-backup-pull <server>}"

# Repository and password file: RESTIC_REPOSITORY, RESTIC_PASSWORD_FILE (root-only, not in git).
set -a
. /etc/digit-backup/falacidadao.env
set +a

BASTION=bastion-backup

# Whatever happens next, switch the VPN off when the script ends.
trap 'ssh "$BASTION" down || true' EXIT
ssh "$BASTION" up

failed=0
for item in postgres mcp-postgres mongo minio openbao config; do
  echo "== $item"
  restic backup --host "$SERVER" --tag "$item" --stdin-filename "$item" \
    --stdin-from-command -- ssh "$SERVER" "$item" || {
    echo "FAILED: $item" >&2
    failed=1
  }
done

# Retention per server and item: keep 7 daily and 4 weekly snapshots, delete the rest.
restic forget --host "$SERVER" --keep-daily 7 --keep-weekly 4 --prune

exit "$failed"
