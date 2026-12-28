#!/usr/bin/env bash
# cn-torvm — idempotent bring-up on kaiser.lan.
#
# Prerequisites (host): amun core + `amun docker`, and the Kauket-managed .env:
#   kauket get kaiser.cn_torvm_env
#   ./setup.sh --staged     first install: everything except consul-register,
#                           so no tailnet route exists while the stack is
#                           proven closed (scripts/selftest.sh)
#   ./setup.sh              the full stack (adds the tailnet registration)
# Checks .env, builds the three local images (the page from the pinned
# unkernel release, the proxy, Tor from Debian's current packages), brings the
# stack up and waits for the health paths. Re-run after `git pull` or a
# `kauket get`. There are no application secrets to generate. No NAS, no NFS.
#
# It uses `docker compose up -d`, which recreates only services whose config
# or image changed. Recreating `wisp`, `tor`, `front` or the sidecar cuts the
# network of every VM that is open; they reconnect by themselves.
set -euo pipefail
cd "$(dirname "$0")"

STAGED=0
case "${1:-}" in
  -h|--help) sed -n '/^#!/d; /^[^#]/q; s/^# \{0,1\}//p' "$0"; exit 0 ;;
  --staged) STAGED=1 ;;
  "") ;;
  *) echo "unknown argument: $1 (try --help)" >&2; exit 2 ;;
esac

log()  { printf '\n\033[1;36m[setup]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
env_get() { grep -E "^${1}=" .env 2>/dev/null | head -1 | cut -d= -f2- || true; }

[[ -f .env ]] || die ".env not found. Run: kauket get kaiser.cn_torvm_env"
# Empty values here would not fail loudly: an empty LAB_DOMAIN makes the proxy
# refuse every browser; an empty DENY_SUFFIXES lets homelab names reach Tor.
for k in LAB_DOMAIN TAILNET_DOMAIN HEADSCALE_DOMAIN INFRA_VPS_TAILNET_IP KAISER_IP DENY_SUFFIXES; do
  [[ -n "$(env_get "$k")" ]] || die "$k is empty in .env (see .env.example)"
done
[[ -n "$(env_get TORVM_AUTHKEY)" ]] || warn "TORVM_AUTHKEY is empty (fine once the sidecar has joined: its state is in the ts_state volume)"

mkdir -p textfile
chmod +x scripts/*.sh wisp/egress-init.sh tor/entrypoint.sh

# ── Local images. Never built at boot: `up -d` only builds a missing image ──
PIN="$(sed -n 's/^ *UNKERNEL_TAG: *//p' docker-compose.yml)"
log "Building the page from unkernel ${PIN}, the proxy and Tor (minutes the first time, seconds after)..."
# The Tor image carries its build time (dashboard, TorvmTorOutdated); it is
# only rebuilt here when missing, and weekly by scripts/tor-rebuild.sh.
docker compose build page wisp
if ! docker image inspect cn-torvm-tor:local >/dev/null 2>&1; then
  TOR_BUILD_TIME="$(date +%s)" docker compose build --pull tor
fi

if [[ $STAGED == 1 ]]; then
  log "Bringing up cn-torvm (staged: no consul-register, so no tailnet route)..."
  # shellcheck disable=SC2046
  docker compose up -d --remove-orphans $(docker compose config --services | grep -vx consul-register)
else
  log "Bringing up cn-torvm..."
  docker compose up -d --remove-orphans
fi

log "Waiting for the front to reach the page and the proxy (127.0.0.1:8017)..."
ok=0
for _ in $(seq 1 60); do
  if curl -fsS -o /dev/null --max-time 3 http://127.0.0.1:8017/healthz 2>/dev/null \
     && [[ "$(curl -fsS --max-time 3 http://127.0.0.1:8017/healthz/wisp 2>/dev/null)" == ok ]]; then ok=1; break; fi
  sleep 2
done
[[ $ok == 1 ]] || die "the health paths did not answer in 2 minutes: docker compose ps; docker compose logs --tail=50 front page wisp"
log "Waiting for Tor to bootstrap (up to 3 minutes)..."
# (grep -c, not -q: under pipefail an early exit of grep fails the pipeline)
tor_ready() { [[ "$(docker compose logs --no-log-prefix tor 2>&1 | grep -c 'Bootstrapped 100%' || true)" != 0 ]]; }
for _ in $(seq 1 90); do tor_ready && break; sleep 2; done
tor_ready || warn "Tor has not bootstrapped yet: docker compose logs tor (the VM has no network until it does; nothing leaks)"
scripts/probe.sh || warn "scripts/probe.sh failed (metrics only)"

LAB="$(env_get LAB_DOMAIN)"
cat <<BANNER

  cn-torvm is up$([[ $STAGED == 1 ]] && echo " (staged: not on the tailnet yet)")

  URL       https://torvm.${LAB}        LAN and tailnet, Authentik (infra-admins)
  Alias     https://torvm.kaiser.lan    redirects to it
  Page      unkernel ${PIN}, no GPU; Tor: $(docker exec cn-torvm-tor-1 tor --version 2>/dev/null | head -1 | cut -c1-40)
  Network   Tor only. No LAN, no NAS, no tailnet, no DNS, no UDP.
  Check     scripts/selftest.sh         every forbidden path, from inside each container
  Metrics   textfile/torvm_probe.prom   → torvm.ts.gn.al:9100 → VPS Prometheus

  First use in a browser: open the URL, click the Tor Browser tile in the Dock.
  Then: amun docker   (boot unit, reconciler, probe, weekly Tor rebuild)
BANNER
