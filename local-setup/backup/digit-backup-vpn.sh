#!/usr/bin/env bash
# Starts or stops the bastion's on-demand VPN for the nightly backup pull.
set -euo pipefail

# Usage: digit-backup-vpn up|down

# The VPN's systemd unit is named on the bastion only, in a root-only file (not in git).
. /etc/digit-backup/vpn.env
: "${VPN_UNIT:?VPN_UNIT must be set in /etc/digit-backup/vpn.env}"

case "${1:-}" in
up)
  systemctl start "$VPN_UNIT"
  # systemctl returns 0 even when the VPN login is refused, so check the service is really running.
  systemctl is-active --quiet "$VPN_UNIT" || {
    echo "VPN did not come up" >&2
    exit 1
  }
  ;;
down) systemctl stop "$VPN_UNIT" ;;
*)
  echo "usage: digit-backup-vpn up|down" >&2
  exit 2
  ;;
esac
