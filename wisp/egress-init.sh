#!/bin/sh
# cn-torvm — firewall for the Wisp proxy, installed in this container's own
# network namespace BEFORE the proxy starts; then the process drops to an
# unprivileged uid with no capabilities, so nothing running here can change
# the rules.
#
# This container sits only on internal Docker networks (no route out, no host
# address on them). These rules are the second layer under that wiring:
#
#   OUTPUT   new TCP to the Tor container's two SOCKS ports. Nothing else:
#            not the page, not the front, not Docker's resolver, not any
#            other address. Replies to the front pass as ESTABLISHED.
#   INPUT    the front on the proxy's port. Nothing else.
#
# Docker's built-in resolver lives on loopback (127.0.0.11), so it is refused
# BEFORE the loopback accept. No LOG rules: the kernel log is shipped to Loki.
# Fail closed: if a rule cannot be installed the script aborts and the proxy
# never starts.
set -eu

: "${TOR_ADDR:?}" "${FRONT_ADDR:?}"
RUN_UID="${RUN_UID:-10001}"

if ! iptables -w -S OUTPUT >/dev/null 2>&1; then
  update-alternatives --set iptables /usr/sbin/iptables-legacy >/dev/null
fi
ipt() { iptables -w "$@"; }

ipt -P INPUT DROP; ipt -P FORWARD DROP; ipt -P OUTPUT DROP
ipt -F INPUT; ipt -F OUTPUT; ipt -F FORWARD

ipt -A OUTPUT -d 127.0.0.11 -m comment --comment "rej:docker-dns" -j REJECT
ipt -A OUTPUT -o lo -j ACCEPT
# Counted, not decided: bytes to Tor (what the VMs sent).
ipt -A OUTPUT -d "$TOR_ADDR" -m comment --comment "out:tor"
ipt -A OUTPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT
ipt -A OUTPUT -p tcp -d "$TOR_ADDR" -m multiport --dports 9050,9150 -m conntrack --ctstate NEW -m comment --comment "new:tor" -j ACCEPT
ipt -A OUTPUT -m comment --comment "rej:other" -j REJECT

ipt -A INPUT -i lo -j ACCEPT
ipt -A INPUT -s "$TOR_ADDR" -m comment --comment "in:tor"
ipt -A INPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT
ipt -A INPUT -p tcp -s "$FRONT_ADDR" --dport 6001 -j ACCEPT

ip6tables -w -P OUTPUT DROP 2>/dev/null || true
ip6tables -w -P INPUT DROP 2>/dev/null || true

# Belt and braces: the rules the design depends on must really be there.
iptables -w -S OUTPUT | grep -q -- '-P OUTPUT DROP' || { echo "[wisp-fw] OUTPUT policy is not DROP"; exit 1; }
iptables -w -S OUTPUT | grep -q -- 'rej:docker-dns' || { echo "[wisp-fw] resolver refusal missing"; exit 1; }
[ "$(iptables -w -S OUTPUT | grep -c -- '-j ACCEPT')" -eq 3 ] || { echo "[wisp-fw] unexpected ACCEPT rules in OUTPUT"; exit 1; }

# No resolver configured either.
: > /etc/resolv.conf 2>/dev/null || true

echo "[wisp-fw] rules installed: only $TOR_ADDR:9050,9150 may be dialled; starting the proxy as uid $RUN_UID"
exec setpriv --reuid="$RUN_UID" --regid="$RUN_UID" --clear-groups \
  --inh-caps=-all --bounding-set=-all node /app/server.mjs
