#!/usr/bin/env python3
"""Generate the cn-torvm dashboard for the VPS Grafana (grafana.lab.gn.al).

    ./grafana/build-dashboard.py [path/to/cn-root-docker]

Writes grafana/dist/torvm.json and, when a cn-root-docker checkout is found
(default: ../cn-root-docker next to this repo), copies it to
tailnet/grafana/provisioning/dashboards/torvm.json there (uid: torvm; keep it
stable). Grafana picks a changed file up within 30 s.

Where the numbers come from (all on the VPS plane, stack="cn-torvm"):
  - job `torvm-node`: the node-exporter in the ts-torvm namespace, whose
    textfile collector carries the torvm_* metrics written every minute by
    scripts/probe.sh and daily by scripts/update-check.sh.
  - job `blackbox-tailnet-http`: probes of https://torvm.lab.gn.al/healthz
    and /healthz/wisp through traefik-lab (ungated paths).
  - ALERTS: the alert group cn-torvm in cn-root-docker's alerts.yml.
  - Loki: {stack="cn-torvm"}, an allow-list of line shapes (promtail).
There is deliberately NO panel about where the VM goes: no metric and no log
line of this stack carries a destination or the exit address. Counts only.
Thresholds follow the alert group; change both together.

Every stat tile carries its state as text; the colour only repeats it.
"""
import json
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent
PROM = {"type": "prometheus", "uid": "prometheus"}
LOKI = {"type": "loki", "uid": "loki"}
PROBES = 'job="blackbox-tailnet-http",instance=~"https://torvm\\\\.lab\\\\.gn\\\\.al/.*"'
DAY = 86400

GREEN = [{"color": "green", "value": None}]
BLUE = [{"color": "blue", "value": None}]
BAD0 = [{"color": "red", "value": None}, {"color": "green", "value": 1}]
BAD1 = [{"color": "green", "value": None}, {"color": "red", "value": 1}]
WARN1 = [{"color": "green", "value": None}, {"color": "orange", "value": 1}]

def vmap(**pairs):
    """Value mappings: vmap(**{"0": ("DOWN", "red"), "1": ("UP", "green")})."""
    return [{"type": "value", "options": {k: {"text": t, "color": c} for k, (t, c) in pairs.items()}}]


UPDOWN = vmap(**{"0": ("DOWN", "red"), "1": ("UP", "green")})


def older_than(warn, crit):
    return [{"color": "green", "value": None}, {"color": "orange", "value": warn}, {"color": "red", "value": crit}]


def q(expr, legend=None, ref="A", instant=False):
    t = {"datasource": PROM, "expr": expr, "refId": ref}
    if legend:
        t["legendFormat"] = legend
    if instant:
        t["instant"] = True
    return t


def row(pid, title, y):
    return {"id": pid, "type": "row", "title": title, "collapsed": False,
            "gridPos": {"x": 0, "y": y, "w": 24, "h": 1}, "panels": []}


def stat(pid, title, targets, x, y, w, h, unit=None, thresholds=None, decimals=None, mappings=None,
         color_mode="value", text_mode="auto", desc=None):
    fc = {"unit": unit} if unit else {}
    if decimals is not None:
        fc["decimals"] = decimals
    fc["thresholds"] = {"mode": "absolute", "steps": thresholds or GREEN}
    if mappings:
        fc["mappings"] = mappings
    for t in targets:
        t["instant"] = True
    panel = {"id": pid, "type": "stat", "title": title, "datasource": PROM, "targets": targets,
             "gridPos": {"x": x, "y": y, "w": w, "h": h},
             "fieldConfig": {"defaults": fc, "overrides": []},
             # Every tile asks for the value now: a series that stopped being
             # written reads "No data", not its last good value.
             "options": {"reduceOptions": {"calcs": ["lastNotNull"], "fields": "", "values": False},
                         "colorMode": color_mode, "graphMode": "none", "textMode": text_mode, "orientation": "auto"}}
    if desc:
        panel["description"] = desc
    return panel


def ts(pid, title, targets, x, y, w, h, unit=None, min_=None, max_=None, stack=False, thresholds=None,
       decimals=None, desc=None, steps=False):
    fc = {"custom": {"lineWidth": 1, "fillOpacity": 10, "showPoints": "never"}}
    if steps:
        fc["custom"]["lineInterpolation"] = "stepAfter"
    if stack:
        fc["custom"]["stacking"] = {"mode": "normal", "group": "A"}
    if unit:
        fc["unit"] = unit
    if decimals is not None:
        fc["decimals"] = decimals
    if min_ is not None:
        fc["min"] = min_
    if max_ is not None:
        fc["max"] = max_
    if thresholds:
        fc["thresholds"] = {"mode": "absolute", "steps": thresholds}
        fc["custom"]["thresholdsStyle"] = {"mode": "line"}
    panel = {"id": pid, "type": "timeseries", "title": title, "datasource": PROM, "targets": targets,
             "gridPos": {"x": x, "y": y, "w": w, "h": h},
             "fieldConfig": {"defaults": fc, "overrides": []},
             "options": {"legend": {"displayMode": "list", "placement": "bottom", "showLegend": True},
                         "tooltip": {"mode": "multi", "sort": "desc"}}}
    if desc:
        panel["description"] = desc
    return panel


def logs(pid, title, expr, x, y, w, h):
    return {"id": pid, "type": "logs", "title": title, "datasource": LOKI,
            "targets": [{"datasource": LOKI, "expr": expr, "refId": "A"}],
            "gridPos": {"x": x, "y": y, "w": w, "h": h},
            "options": {"showTime": True, "wrapLogMessage": True, "sortOrder": "Descending",
                        "dedupStrategy": "none", "enableLogDetails": True, "prettifyLogMessage": False}}


def text(pid, title, md, x, y, w, h):
    return {"id": pid, "type": "text", "title": title, "gridPos": {"x": x, "y": y, "w": w, "h": h},
            "options": {"mode": "markdown", "content": md}}


ABOUT = """\
**Tor VM** — unkernel (Linux in a browser tab) whose only network is Tor: https://torvm.lab.gn.al (LAN: step-ca, tailnet: Let's Encrypt; `torvm.kaiser.lan` redirects). Runbook: `cn-torvm/README.md`.

| | |
|---|---|
| Stack | `~/cn-torvm` on kaiser, project `cn-torvm`: `ts-torvm` (node `torvm`, `tag:svc`), `front` (nginx), `page` (unkernel, one pinned release, no GPU), `wisp` (the proxy: SOCKS to Tor and nothing else), `tor` (Debian's Tor, client only), Consul registration, promtail, node-exporter, watchdog |
| Login | Authentik forward-auth at both Traefiks, group `infra-admins` |
| Network | every connection of a VM is handed to Tor by name. No LAN, no NAS, no tailnet, no DNS, no UDP. Tor connects out through the home connection |
| Wiring | proxy and page on internal networks with no host address; Tor alone has a way out; a firewall in the proxy's and in Tor's namespace (default deny) |
| Privacy | nothing here records a destination: the proxy library's logging is off, Tor scrubs addresses, promtail ships an allow-list, metrics are counts |
| Updates | page pinned in `docker-compose.yml` (daily check, `scripts/upgrade.sh`); Tor rebuilt weekly from Debian's package (`scripts/tor-rebuild.sh`) |
| Boot | `docker-compose@cn-torvm`, no NFS gate; reconciler every 5 min |

**Alerts** (group `cn-torvm`, VPS Prometheus → Keep + e-mail)

| Alert | Severity | Fires when |
|---|---|---|
| TorvmLeak | critical | a forbidden path is open: the proxy's or Tor's namespace reaches something it must not, a firewall is not as designed, the proxy accepts UDP, a homelab name or a foreign Origin |
| TorvmNotTor | critical | check.torproject.org, asked through the proxy, does not see a Tor exit |
| TorvmTorDown | warning | Tor is not bootstrapped for 10 min: VMs have no network (nothing leaks) |
| TorvmTorOutdated | warning | Tor says its version is not recommended, or the image is older than three weeks |
| TorvmPageDown | warning | the page does not answer in-stack for 5 min |
| TorvmWispDown | warning | the proxy does not answer or opens no session for 5 min |
| TorvmProbeStale | warning | `scripts/probe.sh` has not run for 10 min: every tile above is stale |
| TorvmPinStale | info | a newer unkernel release than the pinned one has been out for 30 days |

Also covering it: `PrometheusTargetDown` (job `torvm-node`), `TailnetIngressProbeFailed` / `TailnetIngressSlow`, `ConsulServiceCritical`; on kaiser `BlackboxProbeFailed`, `CertExpired` (LAN names) and `StackRepairLoop`.

The probe's own checks are local: every forbidden attempt is refused by a firewall rule before it is sent, which is why "refused" counters tick once a minute. Every 30 minutes it makes one request to check.torproject.org through Tor.
"""


def dashboard():
    p = []
    y = 0

    p.append(row(1, "State", y)); y += 1
    # 0 if any check failed, else -1 if any could not run, else 1.
    checks_all = '{__name__=~"torvm_leak_wisp_ok|torvm_leak_tor_ok|torvm_fw_rules_ok|torvm_wisp_udp_refused_ok|torvm_wisp_homelab_refused_ok|torvm_wisp_origin_check_ok"}'
    p.append(stat(2, "Closed", [q(f"(0 * count({checks_all} == 0)) or (0 * count({checks_all} == -1) - 1) or (0 * count({checks_all} == 1) + 1)")],
                  0, y, 3, 4, color_mode="background",
                  thresholds=[{"color": "orange", "value": None}, {"color": "red", "value": 0}, {"color": "green", "value": 1}],
                  mappings=vmap(**{"-1": ("not checked", "orange"), "0": ("LEAK", "red"), "1": ("no leak", "green")}),
                  desc="Every leak check at once: from the proxy's namespace only Tor answers; from Tor's namespace nothing private answers; both firewalls are as designed; the proxy refuses UDP, homelab names and other Origins. Alert TorvmLeak. 'not checked' means the proxy or Tor is not running, so some checks could not run: nothing can pass through a stopped proxy, and it is not a leak.") )
    p.append(stat(3, "Exit", [q("torvm_tor_check")], 3, y, 3, 4, color_mode="background",
                  thresholds=[{"color": "orange", "value": None}, {"color": "red", "value": 0}, {"color": "green", "value": 1}],
                  mappings=vmap(**{"-1": ("no verdict", "orange"), "0": ("NOT TOR", "red"), "1": ("Tor", "green")}),
                  desc="check.torproject.org asked through the proxy, every 30 minutes. Alert TorvmNotTor. 'no verdict' means the check did not complete (Tor down or the site slow), not a leak."))
    p.append(stat(4, "Tor", [q("torvm_tor_bootstrap_percent")], 6, y, 3, 4, unit="percent", color_mode="background",
                  thresholds=[{"color": "red", "value": None}, {"color": "orange", "value": 1}, {"color": "green", "value": 100}],
                  desc="Tor's bootstrap progress. Below 100 the VMs have no network. Alert TorvmTorDown."))
    p.append(stat(5, "Proxy", [q("torvm_wisp_session_ok")], 9, y, 3, 4, thresholds=BAD0, mappings=UPDOWN, color_mode="background",
                  desc="A session opens with the page's Origin. Alert TorvmWispDown."))
    p.append(stat(6, "Page", [q('torvm_service_up{service="page"}')], 12, y, 3, 4, thresholds=BAD0, mappings=UPDOWN, color_mode="background",
                  desc="The unkernel page answers in-stack. Alert TorvmPageDown."))
    p.append(stat(7, "Tor version", [q("torvm_tor_version_ok")], 15, y, 3, 4, color_mode="background",
                  thresholds=[{"color": "orange", "value": None}, {"color": "red", "value": 0}, {"color": "green", "value": 1}],
                  mappings=vmap(**{"-1": ("unknown", "orange"), "0": ("NOT recommended", "red"), "1": ("recommended", "green")}),
                  desc="Tor's own verdict on its version, from the consensus. Alert TorvmTorOutdated."))
    p.append(stat(8, "Tailnet ingress", [q(f"min(probe_success{{{PROBES}}})")], 18, y, 3, 4, thresholds=BAD0, mappings=UPDOWN, color_mode="background",
                  desc="https://torvm.lab.gn.al/healthz and /healthz/wisp through traefik-lab. The LAN probes are on grafana.kaiser.lan (service-status)."))
    p.append(stat(9, "Firing alerts", [q('count(ALERTS{alertstate="firing",alertname=~"Torvm.*"}) or vector(0)')], 21, y, 3, 4,
                  thresholds=BAD1, color_mode="background", desc="Alerts of the group cn-torvm that are firing now."))
    y += 4

    p.append(row(10, "Leak checks — each one, every minute", y)); y += 1
    checks = [
        (11, "Proxy namespace", "torvm_leak_wisp_ok", "From the proxy's own namespace nothing answers but Tor's SOCKS port: not kaiser, not the internet, not Docker's resolver, not the page."),
        (12, "Tor namespace", "torvm_leak_tor_ok", "From Tor's namespace no private address answers: kaiser, the LAN resolver, the stack's gateway, the VPS's tailnet address."),
        (13, "Proxy firewall", 'torvm_fw_rules_ok{container="wisp"}', "Default deny, Docker's resolver refused, exactly three accepts (loopback, replies, Tor's two ports)."),
        (14, "Tor firewall", 'torvm_fw_rules_ok{container="tor"}', "Default deny, Docker's resolver refused, every non-public range refused, new TCP out only."),
        (15, "UDP refused", "torvm_wisp_udp_refused_ok", "The proxy refuses UDP streams: no DNS, no QUIC, no WebRTC from the VM."),
        (16, "Homelab refused", "torvm_wisp_homelab_refused_ok", "LAN names, single-label names, private and IPv6 addresses are refused before Tor sees them."),
        (17, "Origin check", "torvm_wisp_origin_check_ok", "A WebSocket from another site, the Home LAN VM's page included, gets no session."),
        (18, "Probe age", None, "scripts/probe.sh runs every minute from root's cron. Alert TorvmProbeStale (10 min)."),
    ]
    for i, (pid, title, expr, desc) in enumerate(checks):
        if expr is None:
            p.append(stat(pid, title, [q("time() - torvm_probe_last_run_timestamp_seconds")], i * 3, y, 3, 3, unit="s", thresholds=older_than(180, 600), desc=desc))
        else:
            p.append(stat(pid, title, [q(expr)], i * 3, y, 3, 3, color_mode="background",
                          thresholds=[{"color": "orange", "value": None}, {"color": "red", "value": 0}, {"color": "green", "value": 1}],
                          mappings=vmap(**{"-1": ("not checked", "orange"), "0": ("FAILED", "red"), "1": ("holds", "green")}),
                          desc=desc + " 'not checked': its container is not running."))
    y += 3
    p.append(ts(19, "Refused by the firewalls, packets per minute",
                [q('rate(torvm_fw_packets_total{rule=~"rej:.*"}[5m]) * 60', "{{container}} {{rule}}")], 0, y, 12, 7, min_=0,
                desc="What each firewall refused. The probe's own attempts are the floor (a few per minute); a VM cannot cause these, because the proxy refuses such destinations first. A rise means something inside a container tried to get out."))
    p.append(ts(20, "Refused by the proxy before Tor, per minute",
                [q("rate(torvm_refused_total[5m]) * 60", "{{reason}}")], 12, y, 12, 7, min_=0,
                desc="By reason: udp, nonpublic (a private address), homelab (a LAN or homelab name), ipv6, invalid. These are VM requests the proxy turned away; no name is kept."))
    y += 7

    p.append(row(30, "Use — counts only, never where", y)); y += 1
    p.append(stat(31, "VMs connected now", [q("torvm_sessions_open or on() (0 * torvm_wisp_session_ok)")], 0, y, 4, 4, thresholds=BLUE, decimals=0))
    p.append(stat(32, "Sessions, 24 h", [q("round(increase(torvm_sessions_total[24h]))")], 4, y, 4, 4, thresholds=BLUE, decimals=0))
    p.append(stat(33, "Connections via Tor, 24 h", [q("round(sum(increase(torvm_streams_total[24h])))")], 8, y, 4, 4, thresholds=BLUE, decimals=0))
    p.append(stat(34, "Failed in Tor, 24 h", [q("round(increase(torvm_socks_failures_total[24h]))")], 12, y, 4, 4, thresholds=BLUE, decimals=0,
                  desc="Connections Tor could not complete: a dead site, a timeout, or Tor not ready."))
    p.append(stat(35, "Received via Tor, 24 h", [q('increase(torvm_tor_bytes_total{dir="in"}[24h])')], 16, y, 4, 4, unit="bytes", thresholds=BLUE))
    p.append(stat(36, "Foreign origins, 24 h", [q('round(increase(torvm_upgrades_refused_total{reason="origin"}[24h]))')], 20, y, 4, 4, thresholds=WARN1, decimals=0,
                  desc="WebSocket upgrades from an Origin that is not this page's. Expected: 0."))
    y += 4
    p.append(ts(37, "Traffic between the proxy and Tor",
                [q('rate(torvm_tor_bytes_total{dir="in"}[5m]) * 8', "received by the VMs"), q('rate(torvm_tor_bytes_total{dir="out"}[5m]) * 8', "sent by the VMs", "B")],
                0, y, 12, 7, unit="bps", min_=0))
    p.append(ts(38, "Connections handed to Tor, per minute",
                [q("rate(torvm_streams_total[5m]) * 60", "{{kind}}")], 12, y, 12, 7, min_=0,
                desc="name: by hostname (everything a program in the VM opens); ip4: a public address; raw: Tor Browser speaking SOCKS itself, one circuit per site."))
    y += 7

    p.append(row(40, "Tor and versions", y)); y += 1
    p.append(stat(41, "Tor", [q("torvm_tor_info", "{{version}} · {{status}}", instant=True)], 0, y, 6, 4, thresholds=BLUE, text_mode="name"))
    p.append(stat(42, "Tor image age", [q("time() - torvm_tor_image_build_timestamp_seconds")], 6, y, 4, 4, unit="s",
                  thresholds=older_than(10 * DAY, 21 * DAY), desc="Rebuilt every Monday from Debian's package (scripts/tor-rebuild.sh). Alert TorvmTorOutdated at three weeks."))
    p.append(stat(43, "Last Tor check", [q("time() - torvm_tor_check_timestamp_seconds")], 10, y, 4, 4, unit="s", thresholds=older_than(2400, 7200)))
    p.append(stat(44, "Page built from", [q("torvm_build_info", "{{unkernel_tag}}", instant=True)], 14, y, 6, 4, thresholds=BLUE, text_mode="name"))
    p.append(stat(45, "Upstream page", [q("torvm_upstream_update_available")], 20, y, 4, 4, thresholds=WARN1, color_mode="background",
                  mappings=vmap(**{"0": ("up to date", "green"), "1": ("newer release", "orange")})))
    y += 4
    p.append(ts(46, "Tor bootstrap", [q("torvm_tor_bootstrap_percent", "bootstrap")], 0, y, 12, 6, unit="percent", min_=0, max_=100, steps=True))
    p.append(ts(47, "Ingress probe duration", [q(f"probe_duration_seconds{{{PROBES}}}", "{{instance}}")], 12, y, 12, 6, unit="s", min_=0,
                thresholds=[{"color": "green", "value": None}, {"color": "red", "value": 5}]))
    y += 6

    p.append(row(50, "Alerts", y)); y += 1
    p.append(ts(51, "Alerts of this stack over time",
                [q('count by (alertname) (ALERTS{alertstate="firing",alertname=~"Torvm.*"})', "{{alertname}}")],
                0, y, 24, 6, min_=0, decimals=0, steps=True, desc="Empty is good."))
    y += 6

    p.append(row(60, "Logs (VPS Loki) — an allow-list; no destination is ever shipped", y)); y += 1
    p.append(logs(61, "Proxy: sessions and refused upgrades (counts, no names)", '{stack="cn-torvm", app="wisp"}', 0, y, 12, 9))
    p.append(logs(62, "Tor: notices and warnings (addresses scrubbed)", '{stack="cn-torvm", app="tor"}', 12, y, 12, 9))
    y += 9

    p.append(row(70, "About", y)); y += 1
    p.append(text(71, "What is configured", ABOUT, 0, y, 24, 24))
    y += 24

    return {
        "annotations": {"list": []}, "editable": True, "graphTooltip": 1, "links": [],
        "panels": p, "refresh": "1m", "schemaVersion": 39,
        "tags": ["homelab", "cn-torvm", "vm"],
        "templating": {"list": []}, "time": {"from": "now-24h", "to": "now"},
        "timezone": "browser", "title": "Tor VM (cn-torvm)", "uid": "torvm", "version": 1,
    }


def write(path, obj):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2, sort_keys=False) + "\n")
    print("wrote", path, f"({len(obj['panels'])} panels)")


if __name__ == "__main__":
    dash = dashboard()
    ids = [x["id"] for x in dash["panels"]]
    assert len(ids) == len(set(ids)), "duplicate panel ids"
    for x in dash["panels"]:
        g = x["gridPos"]
        assert g["x"] + g["w"] <= 24, f"panel {x['id']} overflows the 24-column grid"
    write(ROOT / "dist/torvm.json", dash)
    vps = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT.parent.parent / "cn-root-docker"
    target = vps / "tailnet/grafana/provisioning/dashboards"
    if target.is_dir():
        write(target / "torvm.json", dash)
    else:
        print(f"note: {target} not found — copy grafana/dist/torvm.json there by hand")
