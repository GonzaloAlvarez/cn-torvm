// cn-torvm — the Wisp proxy of the Tor VM. A browser VM cannot open sockets,
// so every connection it makes arrives here over one WebSocket. This proxy
// can do exactly one thing with a connection: hand it to the Tor container
// over SOCKS, by name (tor-socket.mjs). It has no resolver and no other
// socket.
//
// @mercuryworkshop/wisp-js is pinned exactly: this file REPLACES its
// create_stream, the one place where the library would resolve a name and
// dial. With that replaced, the library's own code path to the network is
// gone; `Blocked` sockets and the iptables rules of egress-init.sh are the
// two layers behind it.
//
// Refused before Tor ever sees them:
//   - UDP streams (Tor carries none; no QUIC, no DNS, no WebRTC);
//   - IPv6 and every non-public IPv4 literal;
//   - the homelab's own names (DENY_SUFFIXES) and single-label names, so a
//     LAN name typed in the VM is never sent to a Tor exit.
//
// Privacy: nothing here writes a destination anywhere. The library's logging
// is off; this file's lines start with "[torvm]" and carry counts only
// (promtail forwards nothing else from this container).
import http from "node:http";
import net from "node:net";
import { randomBytes } from "node:crypto";
import { server as wisp, logging } from "@mercuryworkshop/wisp-js/server";
import { TorSocket, Blocked } from "./tor-socket.mjs";

const env = (k, d) => (process.env[k] ?? d);
const list = (v) => v.split(",").map((s) => s.trim().toLowerCase()).filter(Boolean);

const PORT = Number(env("WISP_PORT", "6001"));
const ORIGINS = new Set(env("ALLOWED_ORIGINS", "").split(",").map((s) => s.trim()).filter(Boolean));
const DENY_SUFFIXES = list(env("DENY_SUFFIXES", "lan,local,localhost,internal,home.arpa,gn.al"));
// The address Tor Browser in the VM is pointed at (TEST-NET-1: routable
// nowhere, so it can never be a real host). Piped raw to Tor's port 9150.
const TB_ADDR = env("TB_SOCKS_ADDR", "192.0.2.1"), TB_PORT = 9150;
const started = Math.floor(Date.now() / 1000);

if (!ORIGINS.size || !process.env.TOR_ADDR) {
  console.error("[torvm] ALLOWED_ORIGINS or TOR_ADDR is empty: refusing to start");
  process.exit(1);
}

Object.assign(wisp.options, {
  wisp_version: 1,
  allow_udp_streams: false,
  allow_private_ips: false,
  allow_loopback_ips: false,
  dns_method: (name) => name,      // never reached; and it resolves nothing
  parse_real_ip: false,
});
logging.set_level(logging.NONE);   // its lines name destinations at every level

const m = {
  sessions_open: 0, sessions_total: 0,
  refused_origin_total: 0, refused_path_total: 0,
  streams: { name: 0, ip4: 0, raw: 0 },
  refused: { udp: 0, nonpublic: 0, homelab: 0, ipv6: 0, invalid: 0 },
  socks_fail_total: 0,
  probe_sessions_total: 0, probe_streams_total: 0, probe_refused_total: 0,
};
const isLocal = (a) => a === "127.0.0.1" || a === "::ffff:127.0.0.1" || a === "::1";

function publicV4(a) {
  const o = a.split(".").map(Number);
  if (o.length !== 4 || o.some((x) => !Number.isInteger(x) || x < 0 || x > 255)) return false;
  const [x, y, z] = o;
  return !(x === 0 || x === 10 || x === 127 || x >= 224
    || (x === 100 && y >= 64 && y <= 127) || (x === 169 && y === 254)
    || (x === 172 && y >= 16 && y <= 31) || (x === 192 && y === 168)
    || (x === 192 && y === 0 && (z === 0 || z === 2)) || (x === 198 && (y === 18 || y === 19))
    || (x === 198 && y === 51 && z === 100) || (x === 203 && y === 0 && z === 113));
}
const NAME = /^(?=.{1,253}$)([a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?\.)+[a-z0-9-]{2,63}$/;

// What to do with a destination: { kind, host, port } or { deny: reason }.
function classify(hostIn, port) {
  if (!Number.isInteger(port) || port < 1 || port > 65535) return { deny: "invalid" };
  const host = hostIn.toLowerCase().replace(/\.$/, "");
  if (host === TB_ADDR) return port === TB_PORT ? { kind: "raw" } : { deny: "nonpublic" };
  if (net.isIPv6(host) || host.includes(":")) return { deny: "ipv6" };
  if (net.isIPv4(host)) return publicV4(host) ? { kind: "ip4", host, port } : { deny: "nonpublic" };
  if (!NAME.test(host)) return { deny: host.includes(".") ? "invalid" : "homelab" };  // single label: a LAN name
  if (DENY_SUFFIXES.some((s) => host === s || host.endsWith("." + s))) return { deny: "homelab" };
  return { kind: "name", host, port };
}

const P = wisp.ServerConnection.prototype;
P.create_stream = function (id, type, host, port) {
  const sess = this.ws?.ws?._socket?.torvm;
  const probe = !!sess?.probe;
  const refuse = (why) => {
    if (probe) m.probe_refused_total++; else m.refused[why]++;
    this.send_close_packet(id, 0x48);            // HostBlocked
  };
  if (!sess) return refuse("invalid");
  if (type !== 1) return refuse("udp");
  const d = classify(String(host ?? ""), port);
  if (d.deny) return refuse(d.deny);
  const stream = new wisp.ServerStream(this, id, type, new TorSocket(d, sess.cred));
  this.streams[id] = stream;
  if (probe) m.probe_streams_total++; else m.streams[d.kind]++;
  stream.setup().catch(() => {
    if (!probe) m.socks_fail_total++;
    if (this.streams[id] === stream) this.close_stream(id, 0x03);   // NetworkError
  });
};

const srv = http.createServer((req, res) => {
  if (req.method === "GET" && req.url === "/healthz") {
    res.writeHead(200, { "content-type": "text/plain", "cache-control": "no-store" }).end("ok\n");
  } else if (req.method === "GET" && req.url === "/stats" && isLocal(req.socket.remoteAddress)) {
    res.writeHead(200, { "content-type": "application/json", "cache-control": "no-store" })
      .end(JSON.stringify({ ...m, start_time_seconds: started }) + "\n");
  } else {
    res.writeHead(404, { "content-type": "text/plain" }).end("not found\n");
  }
});

const refuse = (socket, status, text) => {
  socket.end(`HTTP/1.1 ${status} ${text}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
};

srv.on("upgrade", (req, socket, head) => {
  const probe = isLocal(req.socket.remoteAddress);
  if (req.url !== "/wisp/") {
    if (!probe) { m.refused_path_total++; console.warn("[torvm] upgrade refused: path"); }
    return refuse(socket, 404, "Not Found");
  }
  if (!ORIGINS.has(req.headers.origin ?? "")) {
    if (!probe) { m.refused_origin_total++; console.warn("[torvm] upgrade refused: origin"); }
    return refuse(socket, 403, "Forbidden");
  }
  // One Tor identity per VM session: every stream of this WebSocket carries
  // the same random SOCKS credential, and no other session has it.
  socket.torvm = {
    probe,
    cred: { user: Buffer.from("vm-" + randomBytes(8).toString("hex")), pass: Buffer.from(randomBytes(16).toString("hex")) },
  };
  if (probe) m.probe_sessions_total++;
  else {
    const t0 = Date.now();
    m.sessions_total++; m.sessions_open++;
    console.log("[torvm] session open");
    socket.once("close", () => {
      m.sessions_open--;
      console.log(`[torvm] session closed after ${Math.round((Date.now() - t0) / 1000)} s`);
    });
  }
  wisp.routeRequest(req, socket, head, { TCPSocket: Blocked, UDPSocket: Blocked });
});

srv.listen(PORT, "0.0.0.0", () => console.log(`[torvm] proxy on :${PORT}, ${ORIGINS.size} origin(s), tor at ${process.env.TOR_ADDR}`));
for (const sig of ["SIGTERM", "SIGINT"]) process.on(sig, () => process.exit(0));
