#!/bin/sh
# cn-torvm (guest): start Tor Browser on the stack's Tor.
#
# Tor Browser normally starts a Tor of its own. Here that would be Tor inside
# Tor, so it is told not to (TOR_PROVIDER=none: "only set the proxy
# settings") and pointed at @TB_SOCKS_ADDR@:9150. That address exists
# nowhere; the VM's proxy recognises it and connects those bytes to a SOCKS
# port of the stack's Tor, so Tor Browser keeps its own per-site circuit
# isolation. Without a control port there is no circuit display and no
# bridge settings; New Identity still works.
set -eu
[ "$(id -u)" != 0 ] || { echo "torbrowser: run it as the user, not root"; exit 1; }
D="$HOME/tor-browser"
[ -x "$D/Browser/start-tor-browser" ] || { echo "torbrowser: not installed yet (run torvm-install, or the Tor Browser tile)"; exit 1; }
# A bundled Tor running would mean Tor over Tor: refuse.
if pgrep -f 'TorBrowser/Tor/tor' >/dev/null 2>&1; then
  echo "torbrowser: a bundled Tor is running inside the VM (Tor over Tor). Stop it: pkill -f TorBrowser/Tor/tor"
  exit 1
fi
export TOR_PROVIDER=none TOR_SKIP_LAUNCH=1 TOR_SOCKS_HOST=@TB_SOCKS_ADDR@ TOR_SOCKS_PORT=9150
export MOZ_ENABLE_WAYLAND=1
unset TOR_TRANSPROXY TOR_SOCKS_IPC_PATH TOR_CONTROL_HOST TOR_CONTROL_PORT TOR_CONTROL_IPC_PATH TOR_CONTROL_PASSWD
# In the foreground, like every graphical app of this page: the tile's
# terminal is the browser's log window and closes with it. (Detached, the
# browser is killed when that terminal goes.)
echo "torbrowser: starting Tor Browser $(cat "$D/.torvm-version" 2>/dev/null) on this VM's Tor (the first start takes a minute or two; this window closes with the browser)"
exec "$D/Browser/start-tor-browser" "$@"
