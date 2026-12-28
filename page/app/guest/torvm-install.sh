#!/bin/sh
# cn-torvm (guest, as the user): install the official Tor Browser for this
# CPU. The download and its signature come through this VM's network (Tor);
# the signature is checked against the Tor Browser Developers signing key
# that was baked into the page when its image was built (its fingerprint is
# asserted there). Nothing is installed unless the signature verifies.
# Idempotent: an installed browser is left alone (it updates itself).
set -eu
D="$HOME/tor-browser"
K=/usr/share/torvm/tor.keyring
META=https://aus1.torproject.org/torbrowser/update_3/release/downloads.json

if [ -x "$D/Browser/start-tor-browser" ]; then
  echo "torvm-install: Tor Browser $(cat "$D/.torvm-version" 2>/dev/null || echo '?') is installed"
  exit 0
fi
[ "$(id -u)" != 0 ] || { echo "torvm-install: run it as the user, not root"; exit 1; }
[ -s "$K" ] || { echo "torvm-install: the signing keyring is missing (sudo torvm-deps)"; exit 1; }

echo "torvm-install: asking torproject.org for the current release (over Tor)"
# One line, whatever the layout of the file is.
J="$(curl -fsS --retry 3 --max-time 180 "$META" | tr -d '\n\r\t ')"
V="$(printf '%s' "$J" | sed -n 's/.*"version":"\([0-9a-z.]*\)".*/\1/p')"
BIN="$(printf '%s' "$J" | sed -n 's/.*"linux-aarch64":{[^}]*"binary":"\([^"]*\)".*/\1/p')"
SIG="$(printf '%s' "$J" | sed -n 's/.*"linux-aarch64":{[^}]*"sig":"\([^"]*\)".*/\1/p')"
[ -n "$V" ] && [ -n "$BIN" ] && [ -n "$SIG" ] || { echo "torvm-install: could not read the release information"; exit 1; }
case "$BIN" in https://dist.torproject.org/torbrowser/*/tor-browser-linux-aarch64-*.tar.xz) ;; *) echo "torvm-install: unexpected download address"; exit 1 ;; esac
case "$SIG" in "$BIN".asc) ;; *) echo "torvm-install: unexpected signature address"; exit 1 ;; esac

W="$HOME/.cache/torvm"; mkdir -p "$W"; cd "$W"
F="${BIN##*/}"
echo "torvm-install: downloading Tor Browser $V (about 134 MB, over Tor)"
curl -fL --retry 5 --retry-delay 5 -C - --max-time 3600 -o "$F" "$BIN"
curl -fsSL --retry 5 --max-time 180 -o "$F.asc" "$SIG"

echo "torvm-install: verifying the signature"
if ! gpgv --keyring "$K" "$F.asc" "$F"; then
  echo "torvm-install: THE SIGNATURE DOES NOT VERIFY. Nothing was installed; the download was removed."
  rm -f "$F" "$F.asc"
  exit 1
fi

rm -rf "$D.new"; mkdir -p "$D.new"
tar -xJf "$F" -C "$D.new" --strip-components=1
echo "$V" > "$D.new/.torvm-version"
mv "$D.new" "$D"
rm -f "$F" "$F.asc"
echo "torvm-install: Tor Browser $V installed in $D"
