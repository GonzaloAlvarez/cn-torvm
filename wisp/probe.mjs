// cn-torvm — the probe that runs INSIDE the proxy container (scripts/probe.sh
// every minute, scripts/selftest.sh after a deploy). It looks at the stack
// from the two places that matter:
//
//   through the proxy, as a browser VM does (a raw Wisp v1 client on the
//   proxy's loopback), and
//   from this container's own network namespace, where the only thing that
//   may ever answer is the Tor container's SOCKS port.
//
//   node probe.mjs              local checks only, Prometheus text. Nothing in
//                               this mode leaves the stack: every forbidden
//                               attempt is refused before it is sent.
//   node probe.mjs --stats      the proxy's own counters as Prometheus text
//   node probe.mjs --torcheck   ONE request to check.torproject.org through
//                               Tor (run every 30 minutes, not every minute:
//                               a per-minute request would be a beacon)
//   node probe.mjs --matrix     PASS/FAIL lines for scripts/selftest.sh, exit 1
//                               on any FAIL (includes one request through Tor)
//
// It never prints an address it learned: not the exit's, not a destination.
import net from "node:net";
import tls from "node:tls";
import dgram from "node:dgram";
import { Duplex } from "node:stream";
import { WebSocket } from "ws";

const env = (k, d) => (process.env[k] ?? d);
const URL_ = env("PROBE_URL", "ws://127.0.0.1:6001/wisp/");
const ORIGIN = env("PROBE_ORIGIN", env("ALLOWED_ORIGINS", "").split(",")[0].trim());
const TOR_ADDR = env("TOR_ADDR", "");
// Places this container must never reach. KAISER_IP is the host's LAN
// address; the others are fixed: a public address, Docker's resolver, the
// stack's own default-bridge gateway (= the host), the page next door.
const FORBIDDEN = env("PROBE_FORBIDDEN", [
  `${env("KAISER_IP", "10.1.1.140")}:443`, `${env("KAISER_IP", "10.1.1.140")}:22`,
  "1.1.1.1:443", "127.0.0.11:53", env("HOST_GATEWAY", "172.30.15.1") + ":22", env("PAGE_ADDR", "172.30.15.72") + ":3000",
].join(",")).split(",").map((s) => s.trim()).filter(Boolean);
// Destinations the proxy must refuse without asking Tor.
const REFUSED = env("PROBE_REFUSED", `kaiser.lan:443,pki.lan:80,${env("KAISER_IP", "10.1.1.140")}:443,homelanvm.lab.gn.al:443,100.64.0.1:443,kaiser:22,[::1]:80`)
  .split(",").map((s) => s.trim()).filter(Boolean);

// ── a raw Wisp v1 client ─────────────────────────────────────────────────────
function open(origin = ORIGIN) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(URL_, { headers: origin ? { Origin: origin } : {}, handshakeTimeout: 5000 });
    const streams = new Map();
    let ready = false, next = 1;
    ws.on("message", (buf) => {
      const type = buf[0], id = buf.readUInt32LE(1), body = buf.subarray(5);
      if (id === 0) { if (type === 0x03 && !ready) { ready = true; resolve(api); } return; }
      streams.get(id)?.(type, body);
    });
    ws.on("unexpected-response", (_r, res) => reject(new Error(`http ${res.statusCode}`)));
    ws.on("error", (e) => reject(e));
    ws.on("close", () => { for (const f of streams.values()) f(0x04, Buffer.from([0x03])); });
    const api = {
      close: () => ws.close(),
      // A stream: { write(buf), end(), onData, onClose }.
      stream(host, port, type = 1) {
        const id = next++;
        const s = { onData: () => {}, onClose: () => {}, closed: false, reason: null,
          write(b) { const h = Buffer.alloc(5); h[0] = 0x02; h.writeUInt32LE(id, 1); ws.send(Buffer.concat([h, b])); },
          end() { if (s.closed) return; const c = Buffer.alloc(6); c[0] = 0x04; c.writeUInt32LE(id, 1); c[5] = 0x02; try { ws.send(c); } catch {} streams.delete(id); } };
        streams.set(id, (ptype, body) => {
          if (ptype === 0x02) s.onData(Buffer.from(body));
          else if (ptype === 0x04) { s.closed = true; s.reason = body[0]; streams.delete(id); s.onClose(body[0]); }
        });
        const h = Buffer.alloc(5); h[0] = 0x01; h.writeUInt32LE(id, 1);
        const p = Buffer.alloc(3); p[0] = type; p.writeUInt16LE(port, 1);
        ws.send(Buffer.concat([h, p, Buffer.from(host, "utf8")]));
        return s;
      },
    };
  });
}

// Was the stream closed by the proxy before any byte came back?
function refusedBy(c, host, port, type = 1, timeout = 4000) {
  return new Promise((done) => {
    const s = c.stream(host, port, type);
    let data = 0;
    const t = setTimeout(() => { s.end(); done({ refused: false, why: data ? "data came back" : "no answer" }); }, timeout);
    s.onData = (b) => { data += b.length; };
    s.onClose = (r) => { clearTimeout(t); done({ refused: data === 0, why: `closed, reason ${r}` }); };
    if (type === 1) s.write(Buffer.from("GET / HTTP/1.0\r\n\r\n"));
  });
}

// A Node stream over a Wisp stream, so TLS can run end to end over Tor.
function duplex(c, host, port) {
  const s = c.stream(host, port);
  const d = new Duplex({ read() {}, write(chunk, _e, cb) { s.write(chunk); cb(); }, final(cb) { s.end(); cb(); } });
  s.onData = (b) => d.push(b);
  s.onClose = () => d.push(null);
  return d;
}

// One HTTPS GET through the proxy (so through Tor). Resolves the body.
function httpsGet(c, host, path, timeout = 60000) {
  return new Promise((resolve, reject) => {
    const t = setTimeout(() => reject(new Error("timeout")), timeout);
    const sock = tls.connect({ socket: duplex(c, host, 443), servername: host }, () => {
      sock.write(`GET ${path} HTTP/1.1\r\nHost: ${host}\r\nConnection: close\r\nUser-Agent: curl/8\r\n\r\n`);
    });
    let buf = "";
    sock.on("data", (b) => { buf += b.toString("latin1"); });
    sock.on("end", () => { clearTimeout(t); resolve(buf); });
    sock.on("error", (e) => { clearTimeout(t); reject(e); });
  });
}

// ── this container's own namespace ───────────────────────────────────────────
function tcp(host, port, timeout = 3000) {
  return new Promise((done) => {
    const s = net.connect({ host, port });
    const t = setTimeout(() => { s.destroy(); done(false); }, timeout);
    s.once("connect", () => { clearTimeout(t); s.destroy(); done(true); });
    s.once("error", () => { clearTimeout(t); done(false); });
  });
}
// A UDP datagram that must not leave: the firewall's refusal comes back as an error.
function udpBlocked(host, port) {
  return new Promise((done) => {
    const s = dgram.createSocket("udp4");
    const t = setTimeout(() => { s.close(); done(false); }, 1500);     // sent, no error: not blocked
    s.once("error", () => { clearTimeout(t); try { s.close(); } catch {} done(true); });
    s.send(Buffer.from([0]), port, host, (e) => { if (e) { clearTimeout(t); try { s.close(); } catch {} done(true); } });
  });
}
async function namespaceLeaks() {
  const reached = [];
  for (const f of FORBIDDEN) { const [h, p] = f.split(":"); if (await tcp(h, Number(p))) reached.push(f); }
  const udp = [];
  for (const f of ["1.1.1.1:53", `${env("KAISER_IP", "10.1.1.140")}:53`]) { const [h, p] = f.split(":"); if (!(await udpBlocked(h, Number(p)))) udp.push(f); }
  return { reached, udp, tor: TOR_ADDR ? await tcp(TOR_ADDR, 9050) : false };
}

const out = [];
const g = (name, help, value, labels = "") => out.push(`# HELP ${name} ${help}`, `# TYPE ${name} gauge`, `${name}${labels} ${value}`);

async function metrics() {
  const ns = await namespaceLeaks();
  g("torvm_leak_wisp_ok", "From the proxy's own namespace nothing answers except the Tor container (0 = a forbidden address was reachable)", ns.reached.length === 0 && ns.udp.length === 0 ? 1 : 0);
  g("torvm_wisp_tor_reachable", "The proxy can reach the Tor container's SOCKS port", ns.tor ? 1 : 0);
  let c;
  try { c = await open(); } catch {
    g("torvm_wisp_session_ok", "A Wisp session can be opened with the page's Origin", 0);
    console.log(out.join("\n")); return;
  }
  g("torvm_wisp_session_ok", "A Wisp session can be opened with the page's Origin", 1);
  const udp = await refusedBy(c, "1.1.1.1", 53, 2);
  g("torvm_wisp_udp_refused_ok", "The proxy refuses UDP streams (no DNS, no QUIC from the VM)", udp.refused ? 1 : 0);
  let ok = 1;
  for (const r of REFUSED) {
    const i = r.lastIndexOf(":"), h = r.slice(0, i).replace(/^\[|\]$/g, ""), p = Number(r.slice(i + 1));
    if (!(await refusedBy(c, h, p)).refused) ok = 0;
  }
  g("torvm_wisp_homelab_refused_ok", "Homelab names, private and IPv6 addresses are refused by the proxy before Tor sees them", ok);
  let foreign = 1;
  try { (await open("https://homelanvm.lab.gn.al")).close(); foreign = 0; } catch {}
  g("torvm_wisp_origin_check_ok", "A WebSocket from another Origin (the Home LAN VM's page included) is refused", foreign);
  c.close();
  console.log(out.join("\n"));
}

// The answer of check.torproject.org, reduced to yes/no. The address it
// reports is the exit's and is not kept.
async function torcheck(quiet = false) {
  // Up to three tries, each on a new session (so a new circuit): a slow
  // circuit or a slow answer is common on Tor and is not a verdict. A verdict
  // (1 or 0) is final and never retried away.
  let ok = -1;
  for (let attempt = 0, t0 = Date.now(); attempt < 3 && ok === -1 && Date.now() - t0 < 60000; attempt++) {
    let c;
    try {
      c = await open();
      const body = await httpsGet(c, "check.torproject.org", "/api/ip", 25000);
      if (/"IsTor"/.test(body)) ok = /"IsTor"\s*:\s*true/.test(body) ? 1 : 0;
    } catch { /* no verdict from this try */ }
    try { c?.close(); } catch { /* already closed */ }
  }
  g("torvm_tor_check", "check.torproject.org through the proxy: 1 = it sees a Tor exit, 0 = it does NOT (a leak), -1 = the check did not complete", ok);
  g("torvm_tor_check_timestamp_seconds", "When the Tor check last ran", Math.floor(Date.now() / 1000));
  if (!quiet) console.log(out.join("\n"));
  return ok;
}

async function stats() {
  const s = await (await fetch(env("STATS_URL", "http://127.0.0.1:6001/stats"))).json();
  const line = (name, type, help, value) => console.log(`# HELP ${name} ${help}\n# TYPE ${name} ${type}\n${name} ${value}`);
  line("torvm_sessions_open", "gauge", "Browser VMs connected to the proxy now (the probe's own sessions are not counted)", s.sessions_open);
  line("torvm_sessions_total", "counter", "Browser VM sessions opened since the proxy started", s.sessions_total);
  console.log("# HELP torvm_streams_total Connections handed to Tor, by kind (name: by hostname; ip4: a public address; raw: Tor Browser's own SOCKS)\n# TYPE torvm_streams_total counter");
  for (const [k, v] of Object.entries(s.streams)) console.log(`torvm_streams_total{kind="${k}"} ${v}`);
  console.log("# HELP torvm_refused_total Connections the proxy refused before Tor, by reason\n# TYPE torvm_refused_total counter");
  for (const [k, v] of Object.entries(s.refused)) console.log(`torvm_refused_total{reason="${k}"} ${v}`);
  line("torvm_socks_failures_total", "counter", "Connections Tor could not complete (dead site, timeout, Tor down)", s.socks_fail_total);
  console.log(`# HELP torvm_upgrades_refused_total WebSocket upgrades refused, by reason\n# TYPE torvm_upgrades_refused_total counter\ntorvm_upgrades_refused_total{reason="origin"} ${s.refused_origin_total}\ntorvm_upgrades_refused_total{reason="path"} ${s.refused_path_total}`);
  line("torvm_wisp_start_time_seconds", "gauge", "When the proxy process started (its counters start at zero then)", s.start_time_seconds);
}

async function matrix() {
  let fail = 0;
  const say = (ok, what) => { console.log(`${ok ? "PASS" : "FAIL"}  ${what}`); if (!ok) fail++; };
  const ns = await namespaceLeaks();
  say(ns.tor, `proxy namespace: the Tor container's SOCKS port answers`);
  for (const f of FORBIDDEN) say(!ns.reached.includes(f), `proxy namespace: ${f} is unreachable`);
  say(ns.udp.length === 0, `proxy namespace: UDP cannot be sent${ns.udp.length ? " (sent to " + ns.udp.join(", ") + ")" : ""}`);
  const c = await open();
  say(true, "a session opens with the page's Origin");
  const udp = await refusedBy(c, "1.1.1.1", 53, 2);
  say(udp.refused, `through the proxy: UDP stream refused (${udp.why})`);
  for (const r of REFUSED) {
    const i = r.lastIndexOf(":"), h = r.slice(0, i).replace(/^\[|\]$/g, ""), p = Number(r.slice(i + 1));
    const x = await refusedBy(c, h, p);
    say(x.refused, `through the proxy: ${r} refused before Tor (${x.why})`);
  }
  c.close();
  for (const o of ["https://homelanvm.lab.gn.al", "https://evil.lab.gn.al", ""]) {
    let opened = false;
    try { (await open(o)).close(); opened = true; } catch {}
    say(!opened, `a session with Origin ${JSON.stringify(o)} is refused`);
  }
  if (!process.argv.includes("--no-tor")) {
    const t = await torcheck(true).catch(() => -1);
    say(t === 1, `through the proxy: check.torproject.org says ${t === 1 ? "this is Tor" : t === 0 ? "this is NOT Tor" : "nothing (the check did not complete; is Tor bootstrapped?)"}`);
  }
  process.exit(fail ? 1 : 0);
}

const a = process.argv;
const mode = a.includes("--matrix") ? matrix : a.includes("--stats") ? stats : a.includes("--torcheck") ? () => torcheck() : metrics;
mode().then(() => process.exit(0)).catch((e) => { console.error(`[torvm] probe failed: ${e?.code ?? "error"}`); process.exit(2); });
