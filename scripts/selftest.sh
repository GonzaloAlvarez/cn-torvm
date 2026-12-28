#!/usr/bin/env bash
# cn-torvm/scripts/selftest.sh — is the Tor VM's stack closed? Run it after
# every deploy; exit 1 on any FAIL. It tries the forbidden paths from inside
# each container (they are refused by a firewall rule before anything is
# sent), checks the wiring, and makes ONE request through Tor.
#
#   scripts/selftest.sh           everything
#   scripts/selftest.sh --no-tor  skip the request through Tor
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
P="${CN_TORVM_PROJECT:-cn-torvm}"
rc=0
say() { if [ "$1" = 0 ]; then echo "PASS  $2"; else echo "FAIL  $2"; rc=1; fi; }

echo "== the proxy: its own namespace, and what it refuses"
# shellcheck disable=SC2086
docker exec -u 10001 "$P-wisp-1" node /app/probe.mjs --matrix ${1:-} || rc=1

echo "== Tor's namespace: nothing private may answer"
KIP="$(docker exec "$P-wisp-1" printenv KAISER_IP)"
for t in "$KIP 443" "$KIP 22" "$KIP 9100" "172.30.15.193 22" "10.0.0.250 53" "10.0.0.1 443" "100.64.0.1 443" "192.168.1.1 80"; do
  # shellcheck disable=SC2086
  if docker exec -u debian-tor "$P-tor-1" nc -z -w 3 $t 2>/dev/null; then say 1 "Tor's namespace reached ${t/ /:}"; else say 0 "Tor's namespace cannot reach ${t/ /:}"; fi
done
# UDP: the send must fail AND the firewall's last rule must have counted it.
# (An exit status alone proves nothing: nc -u exits 0 whether or not the
# datagram left.)
rejected() { docker exec -u 0 "$P-tor-1" iptables -w -nvxL OUTPUT 2>/dev/null | awk '/rej:other/ {print $1}'; }
before="$(rejected)"
if docker exec -u debian-tor "$P-tor-1" bash -c 'echo x > /dev/udp/1.1.1.1/53' >/dev/null 2>&1; then sent=1; else sent=0; fi
after="$(rejected)"
if [ "$sent" = 0 ] && [ "${after:-0}" -gt "${before:-0}" ]; then say 0 "Tor's namespace cannot send UDP (refused and counted by its firewall)"; else say 1 "Tor's namespace sent UDP (send ok=$sent, refusals counted ${before:-?} -> ${after:-?})"; fi

# t <description> <command...>: PASS when the command succeeds.
t() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then echo "PASS  $d"; else echo "FAIL  $d"; rc=1; fi; }
eq() { [ "$1" = "$2" ]; }
nodefault() { docker exec "$P-$1-1" sh -c 'awk "\$2 == \"00000000\" {f=1} END {exit f}" /proc/net/route'; }
nocaps() { ! docker exec "$P-$1-1" sh -c 'grep -E "^Cap(Prm|Eff|Bnd)" /proc/1/status | grep -v -q "0000000000000000$"'; }
notroot() { [ "$(docker exec "$P-$1-1" sh -c 'awk "/^Uid:/ {print \$2}" /proc/1/status')" != 0 ]; }
listening() { [ "$(ss -tln 2>/dev/null | awk '{print $4}' | grep -c -E "$1" || true)" != 0 ]; }
quiet() { [ "$(docker logs "$P-$1-1" 2>&1 | grep -c -i -E "$2" || true)" = 0 ]; }
ownlines() { [ "$(docker logs "$P-wisp-1" 2>&1 | grep -v -c -E '^\[(torvm|wisp-fw)\] ' || true)" = 0 ]; }

echo "== wiring"
for n in inner tornet; do
  t "network $n is internal" eq "$(docker network inspect -f '{{.Internal}}' "${P}_$n")" true
  t "network $n has no host address" eq "$(docker network inspect -f '{{index .Options "com.docker.network.bridge.gateway_mode_ipv4"}}' "${P}_$n")" isolated
done
for c in wisp page; do t "$c has no default route" nodefault "$c"; done
t "tor is on exactly two networks (tornet, torout)" eq "$(docker inspect -f '{{len .NetworkSettings.Networks}}' "$P-tor-1")" 2
for c in wisp tor; do
  t "$c runs with an empty capability set" nocaps "$c"
  t "$c does not run as root" notroot "$c"
done
t "the sidecar does not forward between its networks" eq "$(docker exec "$P-ts-torvm-1" cat /proc/sys/net/ipv4/ip_forward)" 0

echo "== exposure"
t "the front is published on loopback only" listening '^127\.0\.0\.1:8017$'
if listening ':(9050|9150)$'; then echo "FAIL  a SOCKS port is published on the host"; rc=1; else echo "PASS  no SOCKS port is published on the host"; fi

echo "== logs: no destination"
for c in wisp tor; do t "$c's log names no destination" quiet "$c" '\.onion|check\.torproject|dist\.torproject|aus1\.'; done
t "the proxy logs only its own counted lines" ownlines

[ $rc = 0 ] && echo "SELFTEST PASSED" || echo "SELFTEST FAILED"
exit $rc
