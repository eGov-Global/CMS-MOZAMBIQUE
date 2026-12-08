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

# Pull one item into restic. Up to 3 tries, 15 s apart: the first connection
# right after the VPN comes up can time out.
pull_item() {
  for try in 1 2 3; do
    restic backup --host "$SERVER" --tag "$1" --stdin-filename "$1" \
      --stdin-from-command -- ssh "$SERVER" "$1" && return 0
    echo "try $try failed for $1" >&2
    sleep 15
  done
  return 1
}

failed=0
for item in postgres mcp-postgres mongo minio openbao config; do
  echo "== $item"
  pull_item "$item" || {
    echo "FAILED: $item" >&2
    failed=1
  }
done

# Retention per server and item: keep 7 daily and 4 weekly snapshots, delete the rest.
restic forget --host "$SERVER" --keep-daily 7 --keep-weekly 4 --prune

exit "$failed"
