#!/bin/sh
# cn-torvm — firewall for the Tor client, installed in this container's own
# network namespace BEFORE tor starts; then the process drops to debian-tor
# with no capabilities, so nothing running here can change the rules.
#
# This is the only container of the stack with a way out. What it may send:
#   new TCP connections to PUBLIC addresses, on the outbound interface
# and nothing else:
#   - nothing to any private, shared, link-local, test or multicast range:
#     the home LAN (10/8), every Docker bridge and kaiser itself (172.16/12
#     and the bridge gateway), the tailnet range, 192.168/16
#   - no UDP at all, so no DNS: a Tor client dials relays by address and
#     exits resolve names. Docker's built-in resolver (127.0.0.11) is refused
#     explicitly, because it sits on loopback and would otherwise pass
#   - nothing inbound except the proxy on the two SOCKS ports
# Fail closed: if a rule cannot be installed the script aborts and tor never
# starts. No LOG rules: the kernel log is shipped to Loki.
set -eu

: "${TOR_ADDR:?}" "${WISP_ADDR:?}"
NONPUBLIC="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/3"

if ! iptables -w -S OUTPUT >/dev/null 2>&1; then
  update-alternatives --set iptables /usr/sbin/iptables-legacy >/dev/null
fi
ipt() { iptables -w "$@"; }

# The interface that carries the default route (`torout`); 00000000 is the
# default destination in /proc/net/route.
OUT_IF="$(awk '$2 == "00000000" {print $1; exit}' /proc/net/route)"
[ -n "$OUT_IF" ] || { echo "[tor-fw] no default route: refusing to start"; exit 1; }

ipt -P INPUT DROP; ipt -P FORWARD DROP; ipt -P OUTPUT DROP
ipt -F INPUT; ipt -F OUTPUT; ipt -F FORWARD

ipt -A OUTPUT -d 127.0.0.11 -m comment --comment "rej:docker-dns" -j REJECT
ipt -A OUTPUT -o lo -j ACCEPT
ipt -A OUTPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT
for n in $NONPUBLIC; do ipt -A OUTPUT -d "$n" -m comment --comment "rej:nonpublic" -j REJECT; done
ipt -A OUTPUT -o "$OUT_IF" -p tcp -m conntrack --ctstate NEW -m comment --comment "new:relay" -j ACCEPT
ipt -A OUTPUT -m comment --comment "rej:other" -j REJECT

ipt -A INPUT -i lo -j ACCEPT
ipt -A INPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT
ipt -A INPUT -p tcp -s "$WISP_ADDR" -d "$TOR_ADDR" -m multiport --dports 9050,9150 -j ACCEPT

# IPv6 is off in this namespace (compose sysctl); deny it anyway where the
# tables exist.
ip6tables -w -P OUTPUT DROP 2>/dev/null || true
ip6tables -w -P INPUT DROP 2>/dev/null || true

# Belt and braces: the rules the design depends on must really be there.
iptables -w -S OUTPUT | grep -q -- '-P OUTPUT DROP' || { echo "[tor-fw] OUTPUT policy is not DROP"; exit 1; }
[ "$(iptables -w -S OUTPUT | grep -c -- 'rej:nonpublic')" -ge 13 ] || { echo "[tor-fw] non-public refusals missing"; exit 1; }
iptables -w -S OUTPUT | grep -q -- 'rej:docker-dns' || { echo "[tor-fw] resolver refusal missing"; exit 1; }

# No resolver configured either (the file is Docker's; emptying it is enough).
: > /etc/resolv.conf 2>/dev/null || true

install -d -m 0700 -o debian-tor -g debian-tor /var/lib/tor /run/tor
sed -e "s/@TOR_ADDR@/$TOR_ADDR/g" -e "s/@WISP_ADDR@/$WISP_ADDR/g" /etc/torvm/torrc.tmpl > /run/tor/torrc
# Tor's seccomp sandbox, unless the rehearsal showed this kernel/libc cannot
# take it (TOR_SANDBOX=0 in .env).
[ "${TOR_SANDBOX:-1}" = 1 ] && echo "Sandbox 1" >> /run/tor/torrc
chown debian-tor:debian-tor /run/tor/torrc

echo "[tor-fw] rules installed on $OUT_IF; starting tor as debian-tor"
exec setpriv --reuid=debian-tor --regid=debian-tor --init-groups \
  --inh-caps=-all --bounding-set=-all tor -f /run/tor/torrc
