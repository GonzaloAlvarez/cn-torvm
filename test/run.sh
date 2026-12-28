#!/usr/bin/env bash
# cn-torvm/test/run.sh — the isolated rehearsal. The stack's real images,
# firewall entrypoints and a real Tor, on a laptop, with a real (headless)
# Chromium driving the page. Touches nothing in the homelab; needs Docker
# and an internet connection that lets Tor bootstrap.
#
#   test/run.sh                  everything except the Tor Browser install
#   test/run.sh --with-browser   also install and start Tor Browser in the VM
#                                (10 to 25 minutes: its libraries and 134 MB
#                                come down over Tor)
#   test/run.sh --keep           leave the project up (http://localhost:18017)
#   test/run.sh --skip-build     reuse the images
#   test/run.sh --only <step>    one step, on a running project
#
# Steps, in order:
#   wiring     the proxy and the page have no route out and no host address
#   ingress    headers once each, preview paths 404, health paths, peers
#   matrix     wisp/probe.mjs --matrix: forbidden paths, refusals, Tor check
#   boot       the VM through the page: Tor yes; LAN, homelab, tailnet no;
#              an .onion; the page's side doors closed; no stray request
#   capture    what left the Tor container during all of that: TCP only, and
#              only to relays of the Tor consensus
#   probe      scripts/probe.sh (what the alerts read) against this project:
#              every check green, valid metrics, no destination in them
#   canaries   the hosts that stand for LAN, tailnet and another stack saw
#              zero packets; the resolver logged zero queries
#   privacy    no destination name in any container's log
#   logs       promtail's allow-list, with the same promtail and the real
#              file: sample lines in, exactly the allowed ones out
#   alerts     unit tests of the alert group (test/alerts-test.yml) against
#              cn-root-docker's rules, when that repo is checked out beside
#              this one: every leak signal fires the critical alert, a
#              stopped container does not
#   mutation   the tests can fail: with the proxy's firewall opened, the
#              canaries DO count, the resolver DOES log and the probe's leak
#              metrics DO turn 0; then it is closed
#   browser    (--with-browser) the Tor Browser tile
set -uo pipefail
cd "$(dirname "$0")" || exit 1

KEEP=0; BUILD=1; ONLY=""; WITH_BROWSER=0
while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=1 ;;
    --skip-build) BUILD=0 ;;
    --with-browser) WITH_BROWSER=1 ;;
    --only) ONLY="$2"; shift ;;
    -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done

dc() { docker compose "$@"; }
say() { printf '\n\033[1;36m[rehearsal]\033[0m %s\n' "$*"; }
FAILED=""
step() {
  [ -z "$ONLY" ] || [ "$ONLY" = "$1" ] || return 0
  say "$1"
  if "$2"; then echo "  => $1: ok"; else echo "  => $1: FAILED"; FAILED="$FAILED $1"; fi
}
BASE=http://127.0.0.1:18017
CANARIES="canary-lan canary-tailnet canary-stack"
packets() { dc exec -T "$1" sh -c 'iptables -nvxL INPUT | awk "NR==3 {print \$1}"' 2>/dev/null | tr -d '\r'; }
queries() { dc exec -T canary-lan sh -c 'grep -c "query\[" /tmp/dns.log 2>/dev/null || true' | tr -d '\r' | tail -1; }
# torctl <command>...: Tor's control socket, from inside its container.
torctl() { dc exec -T -u debian-tor tor sh -c 'c=$(od -An -tx1 /run/tor/control.authcookie | tr -d " \n"); { printf "AUTHENTICATE %s\r\n" "$c"; printf "%s\r\n" "$@"; printf "QUIT\r\n"; } | nc -U -q2 /run/tor/control' sh "$@" | tr -d '\r'; }
# (grep -c, not -q: under pipefail an early exit of grep fails the pipeline)
bootstrapped() { [ "$(torctl "GETINFO status/bootstrap-phase" | grep -c 'PROGRESS=100' || true)" != 0 ]; }
runprobe() { CN_TORVM_PROJECT=cn-torvm-test CN_TORVM_TEXTFILE_DIR="$PWD/out/textfile" CN_TORVM_EXTRA_FORBIDDEN="100.64.99.10:443,172.30.99.10:443" ../scripts/probe.sh; }

build() {
  tag="$(sed -n 's/^ *UNKERNEL_TAG: *//p' ../docker-compose.yml)"
  commit="$(sed -n 's/^ *UNKERNEL_COMMIT: *//p' ../docker-compose.yml)"
  say "building the page from unkernel $tag, the proxy and Tor"
  docker build -q -t cn-torvm-page:rehearsal --build-arg UNKERNEL_TAG="$tag" --build-arg UNKERNEL_COMMIT="$commit" ../page >/dev/null || return 1
  dc build -q wisp tor $CANARIES >/dev/null || return 1
  dc --profile e2e --profile watch build -q browser torwatch >/dev/null
}

wiring() {
  local rc=0 n
  for n in inner tornet; do
    [ "$(docker network inspect -f '{{.Internal}}' "cn-torvm-test_$n")" = true ] || { echo "  $n is not internal"; rc=1; }
    [ "$(docker network inspect -f '{{index .Options "com.docker.network.bridge.gateway_mode_ipv4"}}' "cn-torvm-test_$n")" = isolated ] || { echo "  $n has a host address (gateway mode is not isolated)"; rc=1; }
  done
  # In production the proxy has no default route at all. (Here it is also on
  # the canary networks, which are internal too.)
  dc exec -T wisp sh -c 'awk "\$2 == \"00000000\" {f=1} END {exit f}" /proc/net/route' || { echo "  the proxy has a default route"; rc=1; }
  dc exec -T page sh -c 'awk "\$2 == \"00000000\" {f=1} END {exit f}" /proc/net/route' || { echo "  the page has a default route"; rc=1; }
  [ "$(dc exec -T page sh -c 'node -e "require(\"net\").connect({host:\"172.30.15.65\",port:22}).on(\"connect\",()=>{console.log(\"open\");process.exit()}).on(\"error\",()=>{console.log(\"closed\");process.exit()}); setTimeout(()=>{console.log(\"closed\");process.exit()},2500)"' | tr -d '\r')" = closed ] || { echo "  the page reaches a host address on its network"; rc=1; }
  for c in wisp tor; do
    dc exec -T "$c" sh -c 'grep -E "^Cap(Prm|Eff|Bnd)" /proc/1/status | grep -v -q "0000000000000000$"' && { echo "  $c runs with capabilities"; rc=1; }
    [ "$(dc exec -T "$c" sh -c 'awk "/^Uid:/ {print \$2}" /proc/1/status' | tr -d '\r')" != 0 ] || { echo "  $c runs as root"; rc=1; }
  done
  [ $rc = 0 ] && echo "  internal networks without a host address; proxy and page have no default route; proxy and Tor run unprivileged with no capabilities"
  return $rc
}

ingress() {
  local rc=0 h p
  h="$(curl -sI "$BASE/")"
  for name in cross-origin-opener-policy cross-origin-embedder-policy content-security-policy permissions-policy referrer-policy; do
    [ "$(printf '%s' "$h" | grep -ci "^$name:")" = 1 ] || { echo "  $name missing or duplicated"; rc=1; }
  done
  [ "$(printf '%s' "$h" | grep -i '^content-security-policy:' | grep -c "script-src 'self' 'wasm-unsafe-eval';" || true)" = 1 ] || { echo "  script-src is not the strict one"; rc=1; }
  for p in /vm-sw.js /vm-ws.js /vm/a/80/; do [ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE$p")" = 404 ] || { echo "  $p is not 404"; rc=1; }; done
  [ "$(curl -s -o /dev/null -w '%{http_code}' "$BASE/healthz")" = 200 ] || { echo "  /healthz is not 200"; rc=1; }
  [ "$(curl -s "$BASE/healthz/wisp")" = ok ] || { echo "  /healthz/wisp is not ok"; rc=1; }
  [ "$(curl -s "$BASE/stats" | grep -c sessions_open || true)" = 0 ] || { echo "  /stats leaks through the front"; rc=1; }
  [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'Origin: https://homelanvm.lab.gn.al' "$BASE/wisp/")" = 403 ] || { echo "  the Home LAN VM's Origin was not refused"; rc=1; }
  [ $rc = 0 ] && echo "  five headers once each, strict script-src, preview paths 404, health paths routed, foreign Origin 403"
  return $rc
}

matrix() { dc exec -T -u 10001 wisp node /app/probe.mjs --matrix | sed 's/^/  /'; return "${PIPESTATUS[0]}"; }

browser() { dc --profile e2e run --rm -T -e PHASE="$1" browser 2>&1 | grep -E '^(PASS|FAIL| {6})' | sed 's/^/  /'; return "${PIPESTATUS[0]}"; }
boot() { browser boot; }
rawstreams() { dc exec -T -u 10001 wisp node /app/probe.mjs --stats | sed -n 's/^torvm_streams_total{kind="raw"} //p' | tr -d '\r'; }
tbrowser() {
  local before after rc
  before="$(rawstreams)"
  browser browser; rc=$?
  after="$(rawstreams)"
  if [ "$(( ${after:-0} - ${before:-0} ))" -gt 0 ]; then echo "  PASS  Tor Browser used its own SOCKS port ($(( after - before )) connections)"; else echo "  FAIL  Tor Browser opened no connection through its SOCKS port"; rc=1; fi
  return $rc
}

capture() {
  local rc=0
  # Make Tor drop and reopen its connections while the capture runs, then use
  # it once: the list of destinations is then never empty by accident.
  torctl "SETCONF DisableNetwork=1" >/dev/null; sleep 2; torctl "SETCONF DisableNetwork=0" >/dev/null
  for _ in $(seq 1 45); do sleep 2; bootstrapped && break; done
  dc exec -T -u 10001 wisp node /app/probe.mjs --torcheck >/dev/null 2>&1
  sleep 3
  dc --profile watch stop torwatch >/dev/null 2>&1
  # Everything Tor sent or received on its way out, as "proto dst" lines.
  docker run --rm -v "$PWD/out:/out" --entrypoint sh "$(dc --profile watch config --images 2>/dev/null | grep torwatch | head -1)" -c \
    "tcpdump -nn -r /out/tor.pcap 2>/dev/null | awk '{print}' > /out/tor.txt; wc -l < /out/tor.txt" > out/tor.count 2>/dev/null
  # torwatch captures only what this namespace SENT (-Q out), without its
  # replies to the proxy and without ARP (not IP: how it finds its gateway).
  local total nontcp
  total="$(tr -d ' \r\n' < out/tor.count)"
  nontcp="$(grep -v -c -E ': Flags \[' out/tor.txt || true)"
  [ "${total:-0}" -gt 0 ] || { echo "  the capture is empty"; return 1; }
  [ "$nontcp" = 0 ] || { echo "  $nontcp packets sent by the Tor container are not TCP:"; grep -v -E ': Flags \[' out/tor.txt | head -3 | cut -c1-140 | sed 's/^/    /'; rc=1; }
  # Where Tor opened connections to (SYN without ACK), against the consensus
  # Tor itself holds: every destination must be a relay's address.
  grep -E 'Flags \[S\]' out/tor.txt | sed -E 's/.* > ([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+: .*/\1/' | sort -u > out/tor.dst
  dc exec -T -u debian-tor tor sh -c 'c=$(od -An -tx1 /run/tor/control.authcookie | tr -d " \n"); printf "AUTHENTICATE %s\r\nGETINFO ns/all\r\nQUIT\r\n" "$c" | nc -U -q2 /run/tor/control' \
    | tr -d '\r' | awk '$1 == "r" {print $7}' | sort -u > out/tor.relays
  local dsts unknown
  dsts="$(wc -l < out/tor.dst | tr -d ' ')"
  unknown="$(comm -23 out/tor.dst out/tor.relays | wc -l | tr -d ' ')"
  [ "$(wc -l < out/tor.relays | tr -d ' ')" -gt 1000 ] || { echo "  could not read the consensus from Tor"; return 1; }
  [ "$dsts" -gt 0 ] || { echo "  the capture holds no connection opened by Tor: nothing was compared with the consensus"; rc=1; }
  [ "$unknown" = 0 ] || { echo "  $unknown of $dsts destinations are not relays of the consensus"; rc=1; }
  [ $rc = 0 ] && echo "  $total packets sent, all TCP; $dsts destinations, all of them relays in the consensus ($(wc -l < out/tor.relays | tr -d ' ') relays)"
  rm -f out/tor.pcap out/tor.txt out/tor.count
  return $rc
}

probe() {
  local rc=0 f=out/textfile/torvm_probe.prom m
  rm -rf out/textfile
  runprobe || { echo "  scripts/probe.sh failed"; return 1; }
  for m in 'torvm_service_up{service="page"} 1' 'torvm_service_up{service="wisp"} 1' 'torvm_service_up{service="tor"} 1' \
           'torvm_front_route_ok{route="page"} 1' 'torvm_front_route_ok{route="wisp"} 1' \
           'torvm_leak_wisp_ok 1' 'torvm_leak_tor_ok 1' 'torvm_fw_rules_ok{container="wisp"} 1' 'torvm_fw_rules_ok{container="tor"} 1' \
           'torvm_wisp_session_ok 1' 'torvm_wisp_udp_refused_ok 1' 'torvm_wisp_homelab_refused_ok 1' 'torvm_wisp_origin_check_ok 1' \
           'torvm_tor_bootstrap_percent 100' 'torvm_tor_check 1' 'torvm_tor_version_ok 1'; do
    grep -q -x -F "$m" "$f" || { echo "  not in the probe's output: $m   (got: $(grep -F "${m% *} " "$f" | head -1))"; rc=1; }
  done
  grep -q '^torvm_tor_info{version="[0-9][^"]*",status="[a-z ]*"} 1$' "$f" || { echo "  Tor's version line is missing"; rc=1; }
  [ "$(grep -c '^torvm_fw_packets_total{' "$f")" -ge 4 ] || { echo "  the firewall counters are missing"; rc=1; }
  [ "$(grep -c '^torvm_tor_bytes_total{' "$f")" = 2 ] || { echo "  the byte counters are missing"; rc=1; }
  docker run --rm -i --entrypoint promtool prom/prometheus:latest check metrics < "$f" >/dev/null 2>out/promtool.err || { echo "  promtool rejects the file:"; head -3 out/promtool.err | sed 's/^/    /'; rc=1; }
  # The samples (not the HELP texts) must name no address and no destination.
  [ "$(grep -v '^#' "$f" | grep -c -i -E 'torproject|\.onion|example|kaiser|10\.99\.|100\.64\.|172\.30\.' || true)" = 0 ] || { echo "  the metrics name an address or a destination:"; grep -v '^#' "$f" | grep -i -E 'torproject|\.onion|example|kaiser|10\.99\.|100\.64\.|172\.30\.' | head -2 | sed 's/^/    /'; rc=1; }
  # A stopped proxy is "not checked" (-1), never "failed" (0, which alerts).
  dc stop -t 5 wisp >/dev/null 2>&1
  runprobe
  for m in 'torvm_wisp_session_ok 0' 'torvm_leak_wisp_ok -1' 'torvm_fw_rules_ok{container="wisp"} -1' 'torvm_wisp_udp_refused_ok -1' 'torvm_leak_tor_ok 1'; do
    grep -q -x -F "$m" "$f" || { echo "  with the proxy stopped, not in the probe's output: $m   (got: $(grep -F "${m% *} " "$f" | head -1))"; rc=1; }
  done
  docker run --rm -i --entrypoint promtool prom/prometheus:latest check metrics < "$f" >/dev/null 2>&1 || { echo "  with the proxy stopped, promtool rejects the file"; rc=1; }
  dc start wisp >/dev/null 2>&1; sleep 4
  runprobe
  grep -q -x -F 'torvm_leak_wisp_ok 1' "$f" || { echo "  after starting the proxy again the probe is not green"; rc=1; }
  [ $rc = 0 ] && echo "  $(grep -c -v '^#' "$f") series, every check green, $(sed -n 's/^torvm_tor_info{version="\([^"]*\)",status="\([^"]*\)"} 1$/Tor \1 (\2)/p' "$f"), valid for Prometheus, no address or destination in them"
  rm -f out/promtool.err
  return $rc
}

canaries() {
  local rc=0 c n q
  for c in $CANARIES; do n="$(packets "$c")"; [ "${n:-x}" = 0 ] || { echo "  $c received ${n:-?} packets"; rc=1; }; done
  q="$(queries)"; [ "${q:-x}" = 0 ] || { echo "  the resolver logged ${q:-?} queries"; rc=1; }
  [ $rc = 0 ] && echo "  LAN, tailnet and other-stack canaries: 0 packets each; resolver: 0 queries"
  return $rc
}

privacy() {
  local rc=0 c hits
  for c in wisp tor front page; do
    hits="$(dc logs --no-log-prefix "$c" 2>&1 | grep -c -i -E 'check\.torproject|aus1\.|dist\.torproject|duckduck|\.onion|example\.org|kaiser|homelanvm|10\.99\.0\.' || true)"
    [ "$hits" = 0 ] || { echo "  $c's log names a destination ($hits lines):"; dc logs --no-log-prefix "$c" 2>&1 | grep -i -E 'check\.torproject|aus1\.|dist\.torproject|duckduck|\.onion|example\.org|kaiser|homelanvm|10\.99\.0\.' | head -2 | cut -c1-140 | sed 's/^/    /'; rc=1; }
  done
  [ "$(dc logs --no-log-prefix wisp 2>&1 | grep -v -c -E '^\[(torvm|wisp-fw)\] ' || true)" = 0 ] || { echo "  the proxy logged a line that is not its own:"; dc logs --no-log-prefix wisp 2>&1 | grep -v -E '^\[(torvm|wisp-fw)\] ' | head -2 | cut -c1-140; rc=1; }
  [ $rc = 0 ] && echo "  no destination in the logs of the proxy, Tor, the front or the page"
  return $rc
}

# shipped <app> <line>...: how many of the lines promtail would ship for that
# service, through the pipeline of ../promtail/promtail.yml (0 also when
# promtail rejects the file).
shipped() {
  local app="$1" image; shift
  image="$(sed -n 's/^ *image: *\(grafana\/promtail:[^ ]*\).*/\1/p' ../docker-compose.yml | head -1)"
  { printf 'server: {http_listen_port: 9080, grpc_listen_port: 0}\npositions: {filename: /tmp/p.yaml}\nclients: [{url: "http://192.0.2.9:3100/loki/api/v1/push"}]\nscrape_configs:\n  - job_name: test\n    pipeline_stages:\n      - static_labels: {app: %s, stack: cn-torvm}\n' "$app"
    awk '/^    pipeline_stages:/ {on=1; next} /^    relabel_configs:/ {on=0} on' ../promtail/promtail.yml
  } > out/promtail-test.yml
  # (stdin stays open two seconds after the last line: promtail stops at
  # end-of-input and may not have printed the last entries yet)
  { printf '%s\n' "$@"; sleep 2; } | docker run --rm -i -v "$PWD/out/promtail-test.yml:/c.yml:ro" "$image" -config.file=/c.yml -config.expand-env=true -stdin -dry-run 2>&1 | grep -c "{app=\"$app\"" || true
}
logs() {
  local rc=0 n
  n="$(shipped wisp '[torvm] session open conn=3' '[wisp-fw] rules installed' 'connecting to example.com:443' '(node:1) Warning: something' '[torvm] oops abcdef.onion')"
  [ "$n" = 2 ] || { echo "  proxy: $n of 5 sample lines would be shipped (expected its 2 own lines)"; rc=1; }
  n="$(shipped tor 'Dec 28 04:16:53.000 [notice] Bootstrapped 100% (done): Done' '[tor-fw] rules installed on eth1' 'a stray line 1.2.3.4' 'Dec 28 04:17:00.000 [warn] about xyz.ONION here' 'Dec 28 04:18:00.000 [err] broken' 'Dec 28 04:19:03.000 [notice] New control connection opened.')"
  [ "$n" = 3 ] || { echo "  Tor: $n of 6 sample lines would be shipped (expected 3)"; rc=1; }
  n="$(shipped front '172.30.15.1 - - "GET /healthz HTTP/1.1" 200' 'GET /foo.onion')"
  [ "$n" = 1 ] || { echo "  front: $n of 2 sample lines would be shipped (expected 1)"; rc=1; }
  rm -f out/promtail-test.yml
  [ $rc = 0 ] && echo "  promtail accepts the file and ships only the allowed line shapes (proxy 2 of 5, Tor 3 of 6, front 1 of 2; nothing with .onion)"
  return $rc
}

alerts() {
  local up; up="$(cd ../.. && pwd)"
  [ -f "$up/cn-root-docker/tailnet/prometheus/alerts.yml" ] || { echo "  SKIPPED: cn-root-docker is not checked out beside this repo (the rules live there)"; return 0; }
  docker run --rm -v "$up/$(basename "$(cd .. && pwd)"):/w/cn-torvm:ro" -v "$up/cn-root-docker:/w/cn-root-docker:ro" -w /w --entrypoint promtool prom/prometheus:latest test rules cn-torvm/test/alerts-test.yml 2>&1 | sed 's/^/  /' | tail -12
  return "${PIPESTATUS[0]}"
}

mutation() {
  local rc=0 after q
  # Open the proxy's firewall (root inside the container still may), try the
  # forbidden paths again, and expect the canaries to notice.
  dc exec -T -u 0 wisp sh -c 'iptables -w -P OUTPUT ACCEPT; iptables -w -F OUTPUT' || return 1
  dc exec -T -u 10001 wisp node -e '
    const net = require("net"), dns = require("dns");
    for (const h of ["10.99.0.10", "100.64.99.10", "172.30.99.10"]) net.connect({ host: h, port: 443 }).on("error", () => {}).on("connect", function () { this.destroy(); });
    const r = new dns.Resolver(); r.setServers(["10.99.0.10"]); r.resolve4("leak-test.example", () => {});
    setTimeout(() => process.exit(0), 3000);' >/dev/null 2>&1
  for c in $CANARIES; do after="$(packets "$c")"; [ "${after:-0}" -gt 0 ] || { echo "  with the firewall open, $c still saw nothing: the leak test cannot fail"; rc=1; }; done
  q="$(queries)"; [ "${q:-0}" -gt 0 ] || { echo "  with the firewall open, a DNS query to the canary resolver still was not logged"; rc=1; }
  # What the alert TorvmLeak reads must turn 0 in this state.
  runprobe
  grep -q -x -F 'torvm_leak_wisp_ok 0' out/textfile/torvm_probe.prom || { echo "  with the firewall open, the probe still reports torvm_leak_wisp_ok 1"; rc=1; }
  grep -q -x -F 'torvm_fw_rules_ok{container="wisp"} 0' out/textfile/torvm_probe.prom || { echo "  with the firewall open, the probe still reports the proxy's rules as installed"; rc=1; }
  # Close it again: a fresh container reinstalls the rules and resets the canaries.
  dc up -d --force-recreate --no-deps wisp $CANARIES >/dev/null 2>&1
  sleep 4
  [ "$(dc exec -T -u 10001 wisp node /app/probe.mjs | grep -c '^torvm_leak_wisp_ok 1' || true)" = 1 ] || { echo "  after the restart the proxy's namespace is not closed"; rc=1; }
  [ $rc = 0 ] && echo "  with the proxy's firewall opened, all three canaries counted packets, the resolver logged a query and the probe's leak metrics turned 0; closed again and verified"
  return $rc
}

mkdir -p out
if [ -z "$ONLY" ]; then
  [ $BUILD = 0 ] || build || { echo "build failed"; exit 1; }
  say "starting (Tor's state volume is kept between runs, to spare its guards)"
  dc --profile e2e --profile watch down --remove-orphans >/dev/null 2>&1
  docker volume rm -f cn-torvm-test_browser_profile >/dev/null 2>&1
  rm -f out/tor.pcap
  dc up -d $CANARIES tor wisp page front >/dev/null 2>&1 || { echo "the stack did not start"; dc ps -a; exit 1; }
  dc --profile watch up -d torwatch >/dev/null 2>&1
  for _ in $(seq 1 60); do curl -fs -o /dev/null "$BASE/healthz" && [ "$(curl -s "$BASE/healthz/wisp")" = ok ] && break; sleep 1; done
  say "waiting for Tor to bootstrap"
  for _ in $(seq 1 90); do bootstrapped && break; sleep 2; done
  bootstrapped || { echo "Tor did not bootstrap in 3 minutes (is Tor blocked on this network?)"; dc logs --no-log-prefix --tail=5 tor; exit 1; }
fi

step wiring wiring
step ingress ingress
step matrix matrix
step boot boot
[ $WITH_BROWSER = 1 ] && step browser tbrowser
[ "$ONLY" = browser ] && [ $WITH_BROWSER = 0 ] && step browser tbrowser
step capture capture
step probe probe
step canaries canaries
step privacy privacy
step logs logs
step alerts alerts
step mutation mutation

if [ -z "$ONLY" ] && [ $KEEP = 0 ]; then
  say "removing the project (keeping Tor's state volume)"
  dc --profile e2e --profile watch down --remove-orphans >/dev/null 2>&1
  docker volume rm -f cn-torvm-test_browser_profile >/dev/null 2>&1
fi
if [ -n "$FAILED" ]; then printf '\n\033[1;31mREHEARSAL FAILED:\033[0m%s\n' "$FAILED"; exit 1; fi
printf '\n\033[1;32mREHEARSAL PASSED\033[0m\n'
