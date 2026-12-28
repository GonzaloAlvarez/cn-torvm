// cn-torvm — the only outbound socket this proxy has: a SOCKS5 client to the
// Tor container. It implements the socket interface wisp-js's ServerStream
// drives (connect, recv, send, close, pause, resume).
//
// What it guarantees:
//   - it dials one address, TOR_ADDR, and nothing else, ever;
//   - a name is sent to Tor as a name (SOCKS5 address type 3): nothing here
//     resolves it, so there is no DNS to leak;
//   - the session's SOCKS username/password travel with every request, so Tor
//     keeps one VM session's circuits apart from another's (IsolateSOCKSAuth);
//   - errors and logs never carry the destination.
//
// A destination is one of:
//   { kind: "name", host, port }  hostname, resolved by the Tor exit
//   { kind: "ip4",  host, port }  a public IPv4 literal
//   { kind: "raw" }               bytes piped to Tor's second SOCKS port
//                                 unchanged: Tor Browser in the VM speaks
//                                 SOCKS itself there, with a credential per
//                                 site (its own circuit isolation)
import net from "node:net";

const TOR_ADDR = process.env.TOR_ADDR;
const SOCKS_PORT = 9050, RAW_PORT = 9150;
const HIGH = 128;              // chunks queued before the Tor socket is paused
const CONNECT_TIMEOUT_MS = 130_000;  // Tor gives up on a stream after 120 s

export class TorSocket {
  hostname = "-";              // wisp-js reads socket.hostname; never a destination
  #dst; #cred; #sock = null; #queue = []; #waiter = null; #ended = false; #paused = false;

  constructor(dst, cred) { this.#dst = dst; this.#cred = cred; }

  // Exactly n bytes from the socket while it is in paused mode.
  #need(n) {
    const s = this.#sock;
    return new Promise((resolve, reject) => {
      const done = () => { s.off("readable", attempt); s.off("close", fail); s.off("error", fail); };
      const fail = () => { done(); reject(new Error("socks: closed")); };
      const attempt = () => {
        const b = s.read(n);
        if (!b) return;
        done();
        if (b.length === n) resolve(b); else reject(new Error("socks: short read"));
      };
      s.on("readable", attempt); s.once("close", fail); s.once("error", fail);
      attempt();
    });
  }

  async connect() {
    const raw = this.#dst.kind === "raw";
    const s = this.#sock = net.connect({ host: TOR_ADDR, port: raw ? RAW_PORT : SOCKS_PORT, noDelay: true });
    const timer = setTimeout(() => s.destroy(), CONNECT_TIMEOUT_MS);
    try {
      await new Promise((resolve, reject) => {
        s.once("connect", resolve);
        s.once("error", () => reject(new Error("tor unreachable")));
      });
      if (!raw) {
        const { user, pass } = this.#cred, { kind, host, port } = this.#dst;
        s.write(Buffer.from([5, 1, 2]));                       // version 5, one method: username/password
        let r = await this.#need(2);
        if (r[0] !== 5 || r[1] !== 2) throw new Error("socks: method");
        s.write(Buffer.concat([Buffer.from([1, user.length]), user, Buffer.from([pass.length]), pass]));
        r = await this.#need(2);
        if (r[1] !== 0) throw new Error("socks: auth");
        const addr = kind === "ip4"
          ? Buffer.from([1, ...host.split(".").map(Number)])
          : Buffer.concat([Buffer.from([3, host.length]), Buffer.from(host, "ascii")]);
        const p = Buffer.alloc(2); p.writeUInt16BE(port);
        s.write(Buffer.concat([Buffer.from([5, 1, 0]), addr, p]));  // CONNECT
        r = await this.#need(4);
        if (r[1] !== 0) throw new Error(`socks: reply ${r[1]}`);
        // The bound address in the reply: skip it by its type.
        await this.#need(r[3] === 1 ? 6 : r[3] === 4 ? 18 : (await this.#need(1))[0] + 2);
      }
    } catch (e) {
      s.destroy();
      throw e;
    } finally {
      clearTimeout(timer);
    }
    s.on("data", (d) => {
      this.#queue.push(d);
      if (this.#queue.length >= HIGH && !this.#paused) { this.#paused = true; s.pause(); }
      this.#wake();
    });
    s.on("end", () => s.destroy());
    s.on("error", () => {});
    s.on("close", () => { this.#ended = true; this.#wake(); });
    s.resume();
  }

  #wake() { const w = this.#waiter; this.#waiter = null; w?.(); }

  // The next chunk, or null once the stream ended and the queue is empty.
  async recv() {
    while (!this.#queue.length) {
      if (this.#ended) return null;
      await new Promise((r) => (this.#waiter = r));
    }
    const d = this.#queue.shift();
    if (this.#paused && this.#queue.length < HIGH / 2) { this.#paused = false; this.#sock?.resume(); }
    return d;
  }

  send(data) {
    return new Promise((resolve) => {
      if (this.#sock && !this.#sock.destroyed) this.#sock.write(data, () => resolve()); else resolve();
    });
  }

  close() {
    this.#ended = true; this.#queue = [];
    this.#sock?.destroy(); this.#sock = null;
    this.#wake();
  }

  // wisp-js calls these around every chunk; the watermark above is the
  // back-pressure, so they have nothing to do.
  pause() {}
  resume() {}
}

// What a stream gets if wisp-js ever built a socket by itself (it must not:
// server.mjs replaces create_stream). It cannot connect, so a library update
// that changes the call path fails closed.
export class Blocked {
  hostname = "-";
  constructor() {}
  async connect() { throw new Error("blocked"); }
  async recv() { return null; }
  async send() {}
  close() {}
  pause() {}
  resume() {}
}
