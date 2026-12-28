#!/usr/bin/env bash
# cn-torvm/scripts/probe.sh — torvm_* textfile metrics for the stack's
# node-exporter (a one-minute cron job installed by amun-docker from
# resiliency.yml; fine by hand). They feed the alert group `cn-torvm` and the
# dashboard "Tor VM (cn-torvm)" on the VPS Grafana.
#
# Every minute, and nothing in this part leaves the stack (each forbidden
# attempt is refused by a firewall rule before it is sent):
#   torvm_service_up{service}           page, wisp, tor processes answer
#   torvm_front_route_ok{route}         the front reaches the page / the proxy
#   torvm_leak_wisp_ok                  from the proxy's namespace only Tor's
#                                       SOCKS port answers. 0 must never happen
#   (every check below and above is 1 = holds, 0 = FAILED, -1 = not checked
#    because its container is not running: a stopped proxy is not a leak)
#   torvm_leak_tor_ok                   from Tor's namespace no private address
#                                       answers (the LAN, kaiser, the tailnet)
#   torvm_fw_rules_ok{container}        each firewall is installed as designed
#   torvm_wisp_session_ok, torvm_wisp_udp_refused_ok,
#   torvm_wisp_homelab_refused_ok, torvm_wisp_origin_check_ok   (wisp/probe.mjs)
#   torvm_tor_bootstrap_percent         100 = Tor is usable
#   torvm_tor_version_ok / torvm_tor_info{version,status}   Tor's own verdict
#                                       on its version (from the consensus)
#   torvm_tor_image_build_timestamp_seconds   when the Tor image was built
#   torvm_sessions_open / _total, torvm_streams_total{kind},
#   torvm_refused_total{reason}, torvm_socks_failures_total   counts only
#   torvm_tor_bytes_total{dir}          bytes between the proxy and Tor
#   torvm_fw_packets_total{container,rule}   what each firewall let out to
#                                       Tor / relays and what it refused
# Every 30 minutes, ONE request through Tor:
#   torvm_tor_check                     check.torproject.org: 1 Tor, 0 NOT Tor,
#                                       -1 the check did not complete
# No metric carries a destination or the exit address.
#
# Alerts (cn-root-docker/tailnet/prometheus/alerts.yml, group cn-torvm):
# TorvmLeak, TorvmNotTor, TorvmTorDown, TorvmTorOutdated, TorvmPageDown,
# TorvmWispDown, TorvmProbeStale, TorvmPinStale.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

P="${CN_TORVM_PROJECT:-cn-torvm}"
TF="${CN_TORVM_TEXTFILE_DIR:-textfile}"
TORCHECK_EVERY="${CN_TORVM_TORCHECK_EVERY:-1800}"
mkdir -p "$TF"
if command -v flock >/dev/null 2>&1; then exec 9>"$TF/.probe.lock"; flock -n 9 || exit 0; fi

T=25
tmo() { if command -v timeout >/dev/null 2>&1; then timeout "$T" "$@"; else "$@"; fi; }
dex() { tmo docker exec "$@"; }
ok() { if "$@" >/dev/null 2>&1; then echo 1; else echo 0; fi; }
c() { echo "$P-$1-1"; }
running() { [ "$(tmo docker inspect -f '{{.State.Running}}' "$(c "$1")" 2>/dev/null)" = true ]; }
FETCH='fetch(process.argv[1]).then(r=>process.exit(r.ok?0:1),()=>process.exit(1))'
gauge() { printf '# HELP %s %s\n# TYPE %s gauge\n' "$1" "$2" "$1"; }

out="$(mktemp)"
trap 'rm -f "$out"' EXIT
{
  gauge torvm_service_up "The service answers inside the stack"
  echo "torvm_service_up{service=\"page\"} $(ok dex "$(c page)" node -e "$FETCH" http://127.0.0.1:3000/manifest.webmanifest)"
  echo "torvm_service_up{service=\"wisp\"} $(ok dex "$(c wisp)" node -e "$FETCH" http://127.0.0.1:6001/healthz)"
  echo "torvm_service_up{service=\"tor\"} $(ok dex "$(c tor)" sh -c '[ -d "/proc/$(cat /run/tor/tor.pid)" ]')"
  gauge torvm_front_route_ok "The front reaches its upstream (what both Traefiks are sent to)"
  echo "torvm_front_route_ok{route=\"page\"} $(ok dex "$(c front)" wget -qO- http://127.0.0.1:8080/healthz)"
  echo "torvm_front_route_ok{route=\"wisp\"} $(ok dex "$(c front)" wget -qO- http://127.0.0.1:8080/healthz/wisp)"

  # The proxy: its namespace, and what it refuses.
  # (Captured first: a probe that dies half-way must not leave half a list.)
  if W_OUT="$(dex -u 10001 "$(c wisp)" node /app/probe.mjs 2>/dev/null)"; then
    printf '%s\n' "$W_OUT"
  else
    # The proxy is stopped or does not answer: no session, and its checks
    # could not run. -1 ("not checked"), never 0 (which means a leak).
    gauge torvm_wisp_session_ok "A session opens with the page's Origin (0 = the proxy is stopped or does not answer)"
    echo "torvm_wisp_session_ok 0"
    for m in torvm_leak_wisp_ok torvm_wisp_udp_refused_ok torvm_wisp_homelab_refused_ok torvm_wisp_origin_check_ok; do
      gauge "$m" "Not checked: the proxy is stopped or does not answer (-1)"
      echo "$m -1"
    done
  fi
  dex -u 10001 "$(c wisp)" node /app/probe.mjs --stats 2>/dev/null || true

  # Tor's namespace: nothing private may answer. KAISER_IP is the host's LAN
  # address; the rest are the stack's own gateway, the LAN resolver and the
  # VPS's tailnet address.
  KIP="$(dex "$(c wisp)" printenv KAISER_IP 2>/dev/null | tr -d '\r')"
  gauge torvm_leak_tor_ok "From Tor's namespace no private address answers (0 = the LAN, kaiser or the tailnet was reachable; -1 = not checked, Tor is not running)"
  if ! running tor; then
    echo "torvm_leak_tor_ok -1"
  elif dex -u debian-tor "$(c tor)" true 2>/dev/null; then
    leak=1
    # CN_TORVM_EXTRA_FORBIDDEN: more targets, "host:port,host:port" (the rehearsal's canaries).
    IFS=',' read -r -a extra <<< "${CN_TORVM_EXTRA_FORBIDDEN:-}"
    for t in "${KIP:-10.1.1.140}:443" "${KIP:-10.1.1.140}:22" "172.30.15.193:22" "10.0.0.250:53" "100.64.0.1:443" ${extra[@]+"${extra[@]}"}; do
      if dex -u debian-tor "$(c tor)" nc -z -w 2 "${t%:*}" "${t##*:}" 2>/dev/null; then leak=0; fi
    done
    echo "torvm_leak_tor_ok $leak"
  fi

  # The two firewalls, as designed: default deny, the resolver refused, and
  # exactly the accepts each one should have.
  gauge torvm_fw_rules_ok "The container's firewall is installed as designed (default deny; only the intended accepts; -1 = the container is not running)"
  W="$(dex -u 0 "$(c wisp)" iptables -w -S 2>/dev/null || true)"
  if ! running wisp; then echo 'torvm_fw_rules_ok{container="wisp"} -1'
  elif grep -q -- '-P OUTPUT DROP' <<< "$W" && grep -q -- '-P INPUT DROP' <<< "$W" \
     && grep -q 'rej:docker-dns' <<< "$W" && [ "$(grep -c -- '^-A OUTPUT .*-j ACCEPT' <<< "$W")" = 3 ]; then
    echo 'torvm_fw_rules_ok{container="wisp"} 1'; else echo 'torvm_fw_rules_ok{container="wisp"} 0'; fi
  R="$(dex -u 0 "$(c tor)" iptables -w -S 2>/dev/null || true)"
  if ! running tor; then echo 'torvm_fw_rules_ok{container="tor"} -1'
  elif grep -q -- '-P OUTPUT DROP' <<< "$R" && grep -q -- '-P INPUT DROP' <<< "$R" \
     && grep -q 'rej:docker-dns' <<< "$R" && [ "$(grep -c 'rej:nonpublic' <<< "$R")" -ge 13 ] \
     && [ "$(grep -c -- '^-A OUTPUT .*-j ACCEPT' <<< "$R")" = 3 ]; then
    echo 'torvm_fw_rules_ok{container="tor"} 1'; else echo 'torvm_fw_rules_ok{container="tor"} 0'; fi

  # Counters of both firewalls: no addresses, only how much.
  {
    dex -u 0 "$(c wisp)" iptables -w -nvxL 2>/dev/null | sed 's/^/wisp /'
    dex -u 0 "$(c tor)" iptables -w -nvxL 2>/dev/null | sed 's/^/tor /'
  } | awk '
    match($0, /\/\* (out|in|new|rej):[^ ]+ \*\//) {
      split(substr($0, RSTART + 3, RLENGTH - 6), a, ":")
      if (a[1] == "out" || a[1] == "in") by[a[1]] += $3; else pk[$1 "," a[1] ":" a[2]] += $2
    }
    END {
      print "# HELP torvm_tor_bytes_total Bytes between the proxy and Tor (out: what the VMs sent)\n# TYPE torvm_tor_bytes_total counter"
      for (d in by) printf "torvm_tor_bytes_total{dir=\"%s\"} %d\n", d, by[d]
      print "# HELP torvm_fw_packets_total Packets each firewall accepted to Tor or to relays (new:*) or refused (rej:*)\n# TYPE torvm_fw_packets_total counter"
      for (k in pk) { split(k, b, ","); printf "torvm_fw_packets_total{container=\"%s\",rule=\"%s\"} %d\n", b[1], b[2], pk[k] }
    }'

  # Tor's own state, over its control socket (inside the container).
  S="$(dex -u debian-tor "$(c tor)" sh -c 'c=$(od -An -tx1 /run/tor/control.authcookie | tr -d " \n"); printf "AUTHENTICATE %s\r\nGETINFO status/bootstrap-phase\r\nGETINFO version\r\nGETINFO status/version/current\r\nQUIT\r\n" "$c" | nc -U -q1 /run/tor/control' 2>/dev/null | tr -d '\r')"
  pct="$(printf '%s\n' "$S" | sed -n 's/.*BOOTSTRAP PROGRESS=\([0-9]*\).*/\1/p' | head -1)"
  ver="$(printf '%s\n' "$S" | sed -n 's/^250-version=\([0-9A-Za-z.-]*\).*/\1/p' | head -1)"
  st="$(printf '%s\n' "$S" | sed -n 's/^250-status\/version\/current=\(.*\)/\1/p' | head -1)"
  gauge torvm_tor_bootstrap_percent "Tor's bootstrap progress (100 = usable)"
  echo "torvm_tor_bootstrap_percent ${pct:-0}"
  gauge torvm_tor_version_ok "Tor's verdict on its own version from the consensus (1 = recommended or newer)"
  case "${st:-unknown}" in recommended|new|"new in series") echo "torvm_tor_version_ok 1" ;; unknown) echo "torvm_tor_version_ok -1" ;; *) echo "torvm_tor_version_ok 0" ;; esac
  gauge torvm_tor_info "The running Tor version and its status"
  echo "torvm_tor_info{version=\"${ver:-unknown}\",status=\"${st:-unknown}\"} 1"
  bt="$(dex "$(c tor)" printenv TORVM_BUILD_TIME 2>/dev/null | tr -d '\r')"
  gauge torvm_tor_image_build_timestamp_seconds "When the Tor image was built (rebuilt weekly for Debian's security updates)"
  echo "torvm_tor_image_build_timestamp_seconds ${bt:-0}"

  # One request through Tor, at most every TORCHECK_EVERY seconds; its last
  # verdict is repeated in between.
  now="$(date +%s)"; last=0
  [ -s "$TF/.torcheck" ] && last="$(sed -n 's/^torvm_tor_check_timestamp_seconds //p' "$TF/.torcheck" | head -1)"
  if [ $((now - ${last:-0})) -ge "$TORCHECK_EVERY" ] && [ "${pct:-0}" = 100 ]; then
    T=100 dex -u 10001 "$(c wisp)" node /app/probe.mjs --torcheck > "$TF/.torcheck.tmp" 2>/dev/null && mv "$TF/.torcheck.tmp" "$TF/.torcheck"
  fi
  [ -s "$TF/.torcheck" ] && cat "$TF/.torcheck"

  tag="$(tmo docker inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$(c page)" 2>/dev/null || true)"
  gauge torvm_build_info "The unkernel release the running page is built from"
  echo "torvm_build_info{unkernel_tag=\"${tag:-unknown}\"} 1"
  gauge torvm_probe_last_run_timestamp_seconds "When scripts/probe.sh last finished"
  echo "torvm_probe_last_run_timestamp_seconds $(date +%s)"
} > "$out"

cp "$out" "$TF/.torvm_probe.prom.tmp"
chmod 0644 "$TF/.torvm_probe.prom.tmp"
mv "$TF/.torvm_probe.prom.tmp" "$TF/torvm_probe.prom"
