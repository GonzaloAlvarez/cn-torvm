#!/usr/bin/env bash
# cn-torvm/scripts/tor-rebuild.sh — rebuild the Tor image from Debian's
# current packages and swap the container. Weekly cron (resiliency.yml): the
# image is a local build, so this is how Tor's security updates arrive.
# Recreating `tor` cuts the open VMs' connections; they reconnect, and Tor's
# guard state is in a volume, so it keeps its entry guards.
set -euo pipefail
cd "$(dirname "$0")/.."
export TOR_BUILD_TIME; TOR_BUILD_TIME="$(date +%s)"
docker compose -p cn-torvm build --pull --no-cache tor
docker compose -p cn-torvm up -d --no-deps tor
echo "tor-rebuild: $(docker exec cn-torvm-tor-1 tor --version | head -1)"
