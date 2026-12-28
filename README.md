# cn-torvm

**Tor VM**: [unkernel](https://github.com/pithings/unkernel) (a real Linux
kernel in a browser tab) whose only network is Tor. Nothing else: no LAN, no
NAS, no tailnet, no DNS, no UDP, and nothing shared with the Home LAN VM
([cn-homelanvm](../cn-homelanvm/)).

A browser VM cannot open sockets, so unkernel sends every connection of the
VM over one WebSocket to a proxy. In cn-homelanvm that proxy dials for the VM.
Here it can do one thing only: hand the connection to a Tor client, by name.
The rest of this stack exists to keep "Tor or nothing" true when a component
misbehaves.

## At a glance

| | |
|---|---|
| URL | https://torvm.lab.gn.al — LAN (step-ca) and tailnet (Let's Encrypt); `torvm.kaiser.lan` redirects to it |
| Login | Authentik forward-auth at both Traefiks, group `infra-admins` only |
| First use | once per browser, click the **Tor Browser** tile in the Dock: it installs the official Tor Browser (signature-checked, over Tor) and starts it. After that the tile just starts it. The tile's small terminal is the browser's log window: it stays while the browser runs and closes with it |
| Where | kaiser, `~/cn-torvm`, Compose project `cn-torvm`; boot unit `docker-compose@cn-torvm` (no NFS gate) |
| Tailnet node | `torvm`, `tag:svc`; only :8080 and :9100 are used, from the VPS |
| The VM's network | Tor. Tor itself connects out through the home connection (the ISP sees Tor in use; Tor's entry relays see the home address) |
| State | Tor's guard state in the volume `tor_state`. No backup: losing it means new entry guards. The VM's disk is the browser's storage |
| Secrets | Kauket `kaiser.cn_torvm_env`: the tailnet key and addresses, no application secret |
| Updates | `page` pinned to an unkernel release (daily check, `scripts/upgrade.sh`); `tor` rebuilt every Monday from Debian's package (`scripts/tor-rebuild.sh`); both out of Watchtower |
| Dashboard | **Tor VM (cn-torvm)** — https://grafana.lab.gn.al/d/torvm (`grafana/build-dashboard.py`) |
| Alerts | eight rules in the group `cn-torvm` on the VPS Prometheus — table under *Observability* |
| Homepages | "Tor" in the group **VMs** on `home.kaiser.lan` and `home.lab.gn.al` |
| Check it | `scripts/selftest.sh` (every forbidden path, from inside each container) · `test/run.sh` (the whole thing with real Tor, canary hosts and a real browser) |

## The rules, and what enforces each

| Rule | Enforced by | Proven by |
|---|---|---|
| **Tor or nothing.** Every connection goes to Tor by hostname; nothing here resolves names; no UDP; Tor down means no network | `wisp/server.mjs` replaces the proxy library's `create_stream`, so its only socket is `wisp/tor-socket.mjs` (SOCKS5 to `tor`, name included); the firewall in the proxy's namespace (`wisp/egress-init.sh`) allows Tor's two ports and nothing else; Docker's resolver is refused in both containers and neither has a resolver configured | `selftest.sh`; rehearsal: canary resolver logged zero queries, packet capture of what Tor sent |
| **Nothing of the homelab is reachable** from the VM, the proxy or Tor | wiring: `page` and `wisp` only on internal networks with no host address (`gateway_mode_ipv4: isolated`); `tor` alone has a way out and its firewall (`tor/entrypoint.sh`) allows new TCP to public addresses only; the proxy refuses homelab names (`DENY_SUFFIXES`), single-label names, private and IPv6 addresses before Tor sees them | `selftest.sh`; rehearsal: canary hosts on a LAN-like, a tailnet-range and a sibling-bridge network counted zero packets, and counted when the firewall was opened on purpose |
| **No record of where the VM goes** | the proxy library's logging is off and this stack's own lines carry counts only; Tor runs with `SafeLogging 1` at notice level; promtail ships an allow-list of line shapes; metrics have no destination labels; no firewall LOG rules | `selftest.sh`, rehearsal step `privacy` |
| **Separate from the Home LAN VM** | its own address (so its own disk, cookies and service-worker scope in the browser), repo, images, containers and networks; each proxy accepts WebSockets from its own page only | `selftest.sh` (the other page's Origin is refused) |
| **The page talks only to itself; the VM has no bridge into the operator's computer** | `front`: a Content-Security-Policy without inline scripts (`connect-src` this origin only), a Permissions-Policy, 404 for the guest-preview paths. `page/patch.mjs`: no GPU, Vulkan, video decode, camera, microphone, USB, serial, Bluetooth, tailnet client, proxy override, guest `open`/`xdg-open`, preview, clipboard-out, auto-suspend, third-party wallpaper; launcher reduced to the page's own apps and Tor Browser | rehearsal step `boot`: zero requests off-origin, zero policy violations, each side door tried and found closed |

## What to expect in the VM

- **Use Tor Browser for the web.** It is the official build (16.x, aarch64),
  pointed at the stack's Tor with a separate circuit per site. Without a
  control port it shows no circuit display and no bridge settings; New
  Identity works. Everything else in the VM (`curl`, `apt`, `ssh`) is forced
  through Tor too but has none of Tor Browser's protections: do not sign in
  to personal accounts with it.
- **Slow by design**: Tor, software rendering (no GPU on purpose), 2 GiB.
- **`.onion` works.** `curl` refuses `.onion` names by itself; give it Tor's
  SOCKS port: `curl --socks5-hostname 192.0.2.1:9150 …`.
- **No ping, no UDP, no inbound connections, no IPv6.** Names resolve at the
  Tor exit; `getent` shows placeholder addresses.
- **Paste into the VM works; nothing is copied out.** Files leave only when
  you save them out by hand.
- **The disk is the browser's storage** on the device you use, unencrypted,
  until Settings › Storage resets it. `https://torvm.lab.gn.al/?data=0` is a
  session that keeps nothing (Tor Browser has to be installed again in it).
- **Some of upstream's switches are still shown and do nothing here**: the
  Tailscale panel, the proxy address, camera and microphone in Settings. They
  are switched off in the build (`page/patch.mjs`); turning one on changes
  nothing, and the Content-Security-Policy would block it anyway.
- **Use a separate browser profile for this VM** (see *Residual risks*).
- **On the tailnet route the VPS is in the path**: it relays the VM's traffic
  and sees site names and anything a site does not encrypt. On the LAN route
  (bypass the browser's proxy for `torvm.lab.gn.al` and `auth.neptune.lan`)
  it is not involved, and it is the fast route.
- **Not anonymous towards the homelab**: you sign in with Authentik. Session
  times and byte counts are recorded; destinations are not.

## Services and networks

All addresses are inside `172.30.15.0/24`, which this stack owns as four /26.

| Network | Members | Leads to |
|---|---|---|
| `default` .0/26 | `ts-torvm` (.2) | the tailnet (page ingress); publishes `127.0.0.1:8017` |
| `inner` .64/26, internal, no host address | `ts-torvm` (.66, so `front`), `wisp` (.70), `page` (.72) | nowhere |
| `tornet` .128/26, internal, no host address | `wisp` (.130), `tor` (.131) | nowhere |
| `torout` .192/26 | `tor` (.194) | the internet |

| Service | Role |
|---|---|
| `ts-torvm` | tailnet node `torvm`; forwarding off, so it never routes between its two networks |
| `front` | nginx in the sidecar's namespace: admits only the two Traefiks (bridge gateway, VPS tailnet address) to the gated locations; adds the security headers; refuses the preview paths |
| `page` | the unkernel page from one pinned release, built without GL and Vulkan, with the edits of `page/patch.mjs` and the Tor Browser tile (`page/app/`). The Tor Browser signing key is fetched at build and its fingerprint asserted |
| `wisp` | the proxy. Root only while the firewall is installed; then uid 10001 with an empty capability set |
| `tor` | Debian's `tor`, client only (`tor/torrc.tmpl`): two SOCKS ports for the proxy alone, no control port on any network (a unix socket inside the container for the probe). Root only while the firewall is installed; then `debian-tor` with an empty capability set |
| `consul-register`, `promtail`, `node-exporter`, `ts-torvm-watchdog` | tailnet route (gated + ungated health), logs (allow-list), metrics, netns drift |

Two SOCKS ports on purpose. `9050`: every ordinary connection of a VM, with
one random credential per VM session, so one session's circuits are never
shared with another's. `9150`: reached from the VM as the literal
`192.0.2.1:9150` (an address that exists nowhere; the proxy recognises it and
pipes the bytes through). Tor Browser speaks SOCKS there itself, with its own
credential per site.

## First install

Steps marked **(op)** change shared infrastructure.

1. **(op)** Tailnet key on the VPS (`tag:svc`; no ACL change):
   `docker exec cloudnet-headscale-1 headscale preauthkeys create --user 2 --tags tag:svc --expiration 1h`
2. **(op)** Kauket, on the operator Mac: fill a copy of `.env.example`, then
   `kauket add kaiser.cn_torvm_env ./torvm.env --dest /home/gonzalo/cn-torvm/.env --mode 0600`
3. On kaiser: clone to `~/cn-torvm`, `kauket get kaiser.cn_torvm_env`,
   `./setup.sh --staged`, then `scripts/selftest.sh`. Do not go on while it
   reports a FAIL.
4. **(op)** LAN name: `cn-dnsdhcpd/dns/records.tsv` (`torvm.lab.gn.al` →
   `10.1.1.140`, `./seed-dns.sh` on pki) and `LAN_HOSTS` in cn-home's `.env`;
   routers in `cn-home/traefik-lan/dynamic.yml.tmpl`; the dynacat entry.
5. **(op)** Authentik on neptune: `cn-authentik/setup-torvm-proxy-sso.sh`.
6. `./setup.sh`, then **(op)** the VPS side in cn-root-docker (job, probes,
   alert group, dashboard, Glance) and kaiser's probes in cn-observability.
7. `amun docker` on kaiser, then `amun-docker/verify --host kaiser.lan`.

## Deploy

```sh
ssh kaiser.lan 'cd ~/cn-torvm && git pull && ./setup.sh && scripts/selftest.sh'
```

Always run the self-test after a deploy. For a config-only change to one
service: `docker compose -p cn-torvm up -d --force-recreate --no-deps <service>`.
Recreating `wisp`, `tor`, `front` or the sidecar cuts every open VM's network;
it comes back by itself. Keep sidecar recreates away from minutes ending in 4
and 9.

## Health checks first

```sh
docker compose -p cn-torvm ps                     # all Up
scripts/selftest.sh                               # the stack is closed, and Tor answers
docker compose -p cn-torvm logs --tail=20 tor     # "Bootstrapped 100% (done)"
grep -v '^#' textfile/torvm_probe.prom            # what the dashboard sees
```

## Update policy

- **unkernel** is pinned in `docker-compose.yml` and `page/assets.sha256`.
  `scripts/upgrade.sh --latest` in the working copy rewrites the pins and
  trial-builds the page. `page/patch.mjs` carries about twenty edits, each of
  which must match exactly once; a release where one no longer fits **stops
  the build** and names the edit. Fix the edit, never drop it: each closes a
  bridge out of the Tor VM. Then `test/run.sh`, commit, push, deploy.
- **Tor** is Debian stable's package in a local image, rebuilt every Monday
  by `scripts/tor-rebuild.sh` (cron from `resiliency.yml`). `TorvmTorOutdated`
  fires when Tor itself reports its version as not recommended or the image
  is older than three weeks.
- **Tor Browser** is not part of any image: it is installed in each browser's
  VM by the tile and updates itself, through Tor.
- **wisp-js** is pinned exactly in `wisp/package.json`: `server.mjs` replaces
  one of its methods. Bump it only with `test/run.sh`.
- nginx, tailscale, promtail and node-exporter float under kaiser's Watchtower.

## Observability

`scripts/probe.sh` runs every minute (root cron) and writes
`textfile/torvm_probe.prom`; the VPS scrapes `torvm.ts.gn.al:9100` (job
`torvm-node`). Its checks are local: every forbidden attempt is refused by a
firewall rule before it is sent. Every 30 minutes it makes one request to
check.torproject.org through the proxy and keeps only yes or no.

Every leak check is `1` (holds), `0` (FAILED: this is what alerts) or `-1`
(not checked, because its container is not running). A stopped proxy shows
"not checked" on the dashboard and raises `TorvmWispDown`, never `TorvmLeak`.

| Alert | Severity | Fires when |
|---|---|---|
| `TorvmLeak` | critical | a forbidden path is open: the proxy's or Tor's namespace reaches something it must not, a firewall is not as designed, or the proxy accepts UDP, a homelab name or a foreign Origin |
| `TorvmNotTor` | critical | check.torproject.org, asked through the proxy, does not see a Tor exit |
| `TorvmTorDown` | warning | Tor is not bootstrapped for 10 min: the VMs have no network (nothing leaks) |
| `TorvmTorOutdated` | warning | Tor says its version is not recommended, or the image is older than three weeks |
| `TorvmPageDown` | warning | the page does not answer in-stack for 5 min |
| `TorvmWispDown` | warning | the proxy does not answer or opens no session for 5 min |
| `TorvmProbeStale` | warning | the probe has not run for 10 min |
| `TorvmPinStale` | info | a newer unkernel release has been out for 30 days |

If `TorvmLeak` or `TorvmNotTor` fires: `docker compose -p cn-torvm stop wisp`
first (VMs lose their network, nothing else), then `scripts/selftest.sh`.

Logs in the VPS Loki are an allow-list (`promtail/promtail.yml`): the proxy's
`[torvm]` lines (session opened/closed, counts) and Tor's notices.

## Verification

`test/run.sh` is the rehearsal, on a laptop: the real images, firewalls and a
real Tor; canary hosts standing for a LAN, the tailnet range and a sibling
stack, attached to the proxy and to Tor so that "they saw nothing" means the
firewall held; a canary resolver; a packet capture of what the Tor container
sent, compared with the Tor consensus; a headless Chromium that boots the VM
and tries every side door; `scripts/probe.sh` run against the rehearsal (what
the alerts read: every check green, no destination in the metrics); and a
mutation step that opens the proxy's firewall on purpose to show that the
canaries do count and that the leak metrics do turn 0. It also feeds sample
lines through promtail's allow-list with the real promtail, and runs
`test/alerts-test.yml`: unit tests of the alert group (every leak signal fires
the critical alert; a stopped container does not). `--with-browser` also
installs and starts Tor Browser in the VM.

## Residual risks

- **Same-site neighbours.** Every `*.lab.gn.al` app shares a site with this
  page. If hostile code ever ran on this page's address, the CSP stops it
  contacting other lab apps, but it could still navigate the browser to them
  or plant cookies for `lab.gn.al`. Only a separate domain closes that. Here:
  no inline scripts, no guest content on the address, no `open`; and use a
  separate browser profile for this VM.
- **No host-level firewall layer.** The wiring and the in-container rules
  are the enforcement; the processes run without the privilege to change
  them. A second layer on kaiser itself would be an amun change.
- **The VPS on the tailnet route** sees destinations while relaying (not
  logged). The LAN route avoids it.
- **Firefox as the host browser** does not enforce Permissions-Policy; the
  build-time removals in `page/patch.mjs` are the real control there.
- **`reset.html`** (upstream's manual reset page) has an inline script and
  does not work under the CSP; reset from Settings › Storage instead.

## Troubleshooting

- **The VM has no network.** `docker compose -p cn-torvm logs --tail=20 tor`:
  below "Bootstrapped 100%" Tor is still starting, or the home connection or
  pfSense blocks Tor relays. Nothing leaks in that state.
- **Tor Browser says it cannot connect / shows the connect screen.** It was
  started without the launcher. Use the tile or `torbrowser`.
- **`torbrowser: a bundled Tor is running`.** Tor Browser's own Tor was
  started by hand (Tor inside Tor). `pkill -f TorBrowser/Tor/tor`.
- **The signature does not verify.** Nothing was installed. Rebuild the page
  (it refreshes the signing keyring: signing subkeys rotate), then retry.
- **A site refuses Tor or shows a captcha.** That is the site.
- **The page is blank after an upgrade.** The browser console names a
  Content-Security-Policy violation: upstream added something the policy in
  `front/nginx.conf.template` does not allow. Decide whether it should be
  allowed; do not loosen `script-src` or `connect-src` to make it go away.
- **The build stops at `[patch] … expected 1 match`.** Upstream changed the
  line that edit names; adjust `page/patch.mjs`.

## License note

The page image contains unkernel (GPL-2.0-or-later and MIT, see its
`THIRD-PARTY.md`, served at `/licenses.md`) for use inside the homelab; this
repository carries only build instructions and the stack's own files.
