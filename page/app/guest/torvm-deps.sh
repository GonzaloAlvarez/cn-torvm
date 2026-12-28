#!/bin/sh
# cn-torvm (guest, root): the system libraries Tor Browser needs. Tor Browser
# is Firefox ESR underneath, so this installs what Debian's firefox-esr
# depends on, without installing Firefox itself, plus the keyring the
# installer verifies the download with. Idempotent.
set -eu
export DEBIAN_FRONTEND=noninteractive
STAMP=/var/lib/torvm-deps.done

if [ ! -s /usr/share/torvm/tor.keyring ]; then
  base64 -d /usr/share/torvm/tor.keyring.b64 > /usr/share/torvm/tor.keyring
  chmod 0644 /usr/share/torvm/tor.keyring
fi
[ -e "$STAMP" ] && { echo "torvm-deps: libraries already installed"; exit 0; }

deps() { apt-cache depends --no-recommends --no-suggests --no-conflicts --no-breaks --no-replaces --no-enhances firefox-esr 2>/dev/null | awk '$1 == "Depends:" && $2 !~ /^</ {print $2}'; }
LIST="$(deps)"
if [ -z "$LIST" ]; then apt-get update -q </dev/null; LIST="$(deps)"; fi
[ -n "$LIST" ] || { echo "torvm-deps: could not read firefox-esr's dependencies"; exit 1; }
echo "torvm-deps: installing Tor Browser's libraries over Tor (this takes a few minutes)"
# shellcheck disable=SC2086
apt-get install -y -q --no-install-recommends -o DPkg::Lock::Timeout=600 $LIST </dev/null
touch "$STAMP"
