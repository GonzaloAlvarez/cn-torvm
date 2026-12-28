#!/usr/bin/env bash
# cn-torvm/scripts/update-check.sh — is the pinned unkernel release still
# the newest? Daily cron (resiliency.yml). The page image is a local build of
# one release, invisible to Watchtower; this is the pin's notification path
# (dashboard, and the alert TorvmPinStale after 30 days).
#
#   torvm_upstream_update_available            1 = a newer release exists
#   torvm_upstream_info{pinned,latest}         which
#   torvm_upstream_newer_since_timestamp_seconds  when a newer one was first
#                                                  seen (0 while up to date)
#   torvm_update_check_last_success_timestamp_seconds
#
# It follows github.com's /releases/latest redirect: no API quota, no token.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
TF="${CN_TORVM_TEXTFILE_DIR:-textfile}"
mkdir -p "$TF"
PINNED="$(sed -n 's/^ *UNKERNEL_TAG: *//p' docker-compose.yml)"
LATEST="$(curl -fsSI --max-time 30 https://github.com/pithings/unkernel/releases/latest 2>/dev/null \
  | tr -d '\r' | sed -n 's#^[Ll]ocation: .*/releases/tag/##p' | tail -1)"
[ -n "$PINNED" ] && [ -n "$LATEST" ] || { echo "update-check: could not read the pin or the latest release" >&2; exit 1; }

STATE="$TF/.newer_since"
now="$(date +%s)"
if [ "$PINNED" = "$LATEST" ]; then
  rm -f "$STATE"; avail=0; since=0
else
  [ -s "$STATE" ] || echo "$now" > "$STATE"
  avail=1; since="$(cat "$STATE")"
fi
cat > "$TF/.torvm_update.prom.tmp" <<PROM
# HELP torvm_upstream_update_available A newer unkernel release than the pinned one exists
# TYPE torvm_upstream_update_available gauge
torvm_upstream_update_available $avail
# HELP torvm_upstream_info The pinned unkernel release and the newest one upstream
# TYPE torvm_upstream_info gauge
torvm_upstream_info{pinned="$PINNED",latest="$LATEST"} 1
# HELP torvm_upstream_newer_since_timestamp_seconds When a newer release than the pin was first seen (0: up to date)
# TYPE torvm_upstream_newer_since_timestamp_seconds gauge
torvm_upstream_newer_since_timestamp_seconds $since
# HELP torvm_update_check_last_success_timestamp_seconds When the update check last succeeded
# TYPE torvm_update_check_last_success_timestamp_seconds gauge
torvm_update_check_last_success_timestamp_seconds $now
PROM
chmod 0644 "$TF/.torvm_update.prom.tmp"
mv "$TF/.torvm_update.prom.tmp" "$TF/torvm_update.prom"
echo "update-check: pinned $PINNED, latest $LATEST"
