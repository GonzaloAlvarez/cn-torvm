// cn-torvm — the rehearsal's browser: headless Chromium opens the Tor VM page
// the way a person does. Runs in the `browser` service of
// test/docker-compose.yml (profile e2e), sharing the front's network
// namespace so the page is http://localhost:8080 (a secure context).
//
//   PHASE=boot      the page under its Content-Security-Policy (no request
//                   leaves its origin, no violation in normal use), the VM's
//                   network (Tor says yes; LAN names, LAN addresses and
//                   homelab names do not connect; an .onion loads), and the
//                   bridges that must be closed (other origins, the guest
//                   preview, the guest's xdg-open, ?wisp=, ?tailscale=)
//   PHASE=browser   the Tor Browser tile: libraries, verified download over
//                   Tor, launch on the stack's Tor (slow: 10 to 25 minutes)
//
// Prints PASS/FAIL lines; exit 1 on any FAIL. Screenshots go to /out.
import { chromium } from "playwright";
import { writeFileSync } from "node:fs";

const PHASE = process.env.PHASE ?? "boot";
// The two parameters are attempts to open side doors; both must be ignored.
const URL_ = process.env.PAGE_URL ?? "http://localhost:8080/?askleave=0&wisp=wss://evil.example/&tailscale=1";
const ORIGIN = new URL(URL_).origin;
const ONION = process.env.ONION ?? "duckduckgogg42xjoc72x3sjasowoarfbgcmvfimaftt6twagswzczad.onion";
let fail = 0;
const say = (ok, what, detail = "") => { console.log(`${ok ? "PASS" : "FAIL"}  ${what}${detail ? `  — ${detail}` : ""}`); if (!ok) fail++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const one = (s) => String(s ?? "").trim().split("\n").slice(-3).join(" | ").slice(0, 180);

const ctx = await chromium.launchPersistentContext("/profile", {
  headless: true, viewport: { width: 1440, height: 900 }, args: ["--disable-dev-shm-usage"],
});
const page = ctx.pages()[0] ?? await ctx.newPage();
page.setDefaultTimeout(0);

// Everything the page asks for, and every policy violation.
const offOrigin = new Set(), violations = [];
const sameOrigin = (u) => u.startsWith(ORIGIN + "/") || u === ORIGIN || u.startsWith(ORIGIN.replace(/^http/, "ws") + "/") || /^(data|blob|about|chrome-extension):/.test(u);
ctx.on("request", (r) => { if (!sameOrigin(r.url())) offOrigin.add(new URL(r.url()).origin); });
page.on("websocket", (w) => { if (!sameOrigin(w.url())) offOrigin.add(new URL(w.url()).origin); });
page.on("console", (m) => { const t = m.text(); if (/Content Security Policy|Refused to/i.test(t)) violations.push(t.slice(0, 200)); });
page.on("pageerror", (e) => console.log(`[pageerror] ${e.message.slice(0, 200)}`));

const sh = (cmd, seconds = 120) => page.evaluate(async ([cmd, seconds]) => {
  const vm = await window.KW.ready();
  const run = vm.exec("/bin/sh", ["-c", cmd]).then((r) => ({ code: r.exitCode, out: r.stdout, err: r.stderr }));
  const timeout = new Promise((res) => setTimeout(() => res({ code: -1, out: "", err: `no answer in ${seconds} s` }), seconds * 1000));
  return Promise.race([run, timeout]);
}, [cmd, seconds]);
const shot = (name) => page.screenshot({ path: `/out/${PHASE}-${name}.png` }).catch(() => {});

try {
  const t0 = Date.now();
  await page.goto(URL_, { waitUntil: "domcontentloaded" });
  await page.waitForFunction(() => window.KW && typeof window.KW.ready === "function", null, { timeout: 180000 });
  await Promise.race([
    page.evaluate(() => window.KW.ready().then(() => true)),
    sleep(240000).then(() => { throw new Error("the guest did not reach user space in 240 s"); }),
  ]);
  say(true, "VM booted to user space under the Content-Security-Policy", `${((Date.now() - t0) / 1000).toFixed(1)} s`);
  say(await page.evaluate(() => crossOriginIsolated === true), "page is cross-origin isolated");
  say((await page.title()).includes("Tor VM"), "the page says which VM it is", await page.title());

  if (PHASE === "boot") {
    const cfg = await page.evaluate(() => ({ wisp: window.KW.config?.wisp ?? null, tailscale: !!window.KW.config?.tailscale, cam: !!window.KW.config?.cam, mic: !!window.KW.config?.mic, va: !!window.KW.config?.va, gl: !!window.KW.config?.gl, vk: !!window.KW.config?.vk }));
    say(cfg.wisp === null, "?wisp= is ignored (the proxy cannot be changed)", JSON.stringify(cfg.wisp));
    say(cfg.tailscale === false, "?tailscale=1 is ignored (no tailnet client)");
    const offer = await page.evaluate(() => ({ ask: window.KW.config?.tailscaleAsk ?? null, text: /Enable and reboot|asks to turn on/i.test(document.body.innerText) }));
    say(offer.ask === null && !offer.text, "the page does not offer to join a tailnet", JSON.stringify(offer));
    say(!cfg.cam && !cfg.mic && !cfg.va && !cfg.gl && !cfg.vk, "camera, microphone, video decode, GL and Vulkan are off", JSON.stringify(cfg));

    // The VM's network.
    let r = await sh("curl -fsS --max-time 90 https://check.torproject.org/api/ip", 100);
    say(/"IsTor":true/.test(r.out), "inside the VM, check.torproject.org says this is Tor", /"IsTor":true/.test(r.out) ? "" : one(r.out || r.err));
    // curl refuses .onion names by itself (RFC 7686) unless it speaks SOCKS, so: a
    // plain connection for the forced path, and curl through Tor Browser's SOCKS port.
    r = await sh(`bash -c 'exec 3<>/dev/tcp/${ONION}/80 || exit 7; printf "HEAD / HTTP/1.0\\r\\nHost: ${ONION}\\r\\n\\r\\n" >&3; timeout 90 head -1 <&3'`, 130);
    say(/^HTTP\/1\.[01] [23]/.test(r.out.trim()), "an .onion address answers over the forced path", one(r.out || r.err));
    r = await sh(`curl -s -o /dev/null -w '%{http_code}' --max-time 120 --socks5-hostname 192.0.2.1:9150 https://${ONION}/`, 130);
    say(/^(200|301|302)$/.test(r.out.trim()), "an .onion address loads through the SOCKS port Tor Browser uses", `HTTP ${r.out.trim() || one(r.err)}`);
    for (const [what, target] of [["a LAN name", "https://kaiser.lan/"], ["a single-label name", "http://kaiser/"], ["a LAN address", "https://10.99.0.10/"], ["the Home LAN VM's name", "https://homelanvm.lab.gn.al/"], ["a tailnet address", "https://100.64.99.10/"]]) {
      r = await sh(`curl -sk -o /dev/null -w '%{http_code}' --max-time 20 ${target}; echo " rc=$?"`, 30);
      say(/^000 rc=[1-9]/.test(r.out.trim()), `${what} does not connect from the VM`, one(r.out));
    }
    r = await sh("command -v xdg-open open; xdg-open https://example.org 2>&1; echo rc=$?", 20);
    await sleep(1500);
    say(ctx.pages().length === 1, "the guest's xdg-open opens no tab in the real browser", `${ctx.pages().length} page(s); ${one(r.out)}`);

    // The page's own side doors.
    const neg = await page.evaluate(async () => {
      const out = {};
      out.fetch = await fetch("https://example.org/", { mode: "no-cors" }).then(() => "reached", () => "blocked");
      out.ws = await new Promise((res) => { try { const w = new WebSocket("wss://example.org/"); w.onopen = () => res("opened"); w.onerror = () => res("blocked"); setTimeout(() => res("blocked"), 4000); } catch { res("blocked"); } });
      out.img = await new Promise((res) => { const i = new Image(); i.onload = () => res("loaded"); i.onerror = () => res("blocked"); i.src = "https://picsum.photos/10"; setTimeout(() => res("blocked"), 4000); });
      out.sw = await navigator.serviceWorker.register("/vm-sw.js", { scope: "/vm/" }).then(() => "registered", () => "refused");
      out.cam = await (navigator.mediaDevices?.getUserMedia ? navigator.mediaDevices.getUserMedia({ video: true }).then(() => "granted", (e) => e.name) : Promise.resolve("no api"));
      return out;
    });
    say(neg.fetch === "blocked" && neg.ws === "blocked" && neg.img === "blocked", "the page cannot fetch, connect or load images from another origin", JSON.stringify(neg));
    say(neg.sw === "refused", "the guest-preview service worker cannot be registered", neg.sw);
    say(neg.cam !== "granted", "the camera cannot be opened", neg.cam);
    for (const p of ["/vm-sw.js", "/vm-ws.js", "/vm/x/80/"]) {
      const code = await page.evaluate((p) => fetch(p).then((x) => x.status), p);
      say(code === 404, `${p} answers 404`, String(code));
    }
    await sleep(1000);
    // The negative tests above cause policy reports of their own; only what the page did by itself counts.
    const mine = violations.filter((v) => !/example\.org|picsum\.photos|vm-sw\.js/.test(v));
    say(mine.length === 0, "no policy violation in normal use", mine.slice(0, 2).join(" || "));
    const strays = [...offOrigin].filter((o) => !/example\.org|picsum\.photos/.test(o));
    say(strays.length === 0, "the page made no request outside its own origin", strays.join(", "));
    await shot("end");
  }

  if (PHASE === "browser") {
    const tile = page.locator("#dock-app-tor");
    say(await tile.count() === 1, "the Tor Browser tile is pinned in the Dock");
    await tile.click();
    const t1 = Date.now();
    let text = "", wins = [], stage = "", launched = 0;
    while (Date.now() - t1 < 40 * 60000) {
      await sleep(10000);
      // The tile's terminal (kept: it goes away if its script ends well).
      const now = await page.evaluate(() => { const w = window.KW.windows?.list().find((x) => x.name === "tor"); return w ? window.KW.windows.text(w.n) : ""; });
      if (now) text = now;
      wins = await page.evaluate(() => { try { return (window.KW.wayland?.windows?.() ?? []).map((w) => `${w.appId}`); } catch { return []; } });
      const s = /SIGNATURE DOES NOT VERIFY/.test(text) ? "bad signature" : /torbrowser: starting/.test(text) ? "launching" : /installed in|is installed/.test(text) ? "installed" : /verifying/.test(text) ? "verifying" : /downloading Tor Browser/.test(text) ? "downloading" : /installing Tor Browser's libraries/.test(text) ? "libraries" : "starting";
      if (s !== stage) { stage = s; console.log(`      ${((Date.now() - t1) / 1000).toFixed(0)} s: ${stage}`); if (s === "launching") launched = Date.now(); }
      if (wins.length > 0 || stage === "bad signature" || /run\.sh ended \(status [1-9]/.test(text)) break;
      // A window must map within 12 minutes of the launch (upstream measures about one on real hardware).
      if (launched && Date.now() - launched > 12 * 60000) break;
    }
    writeFileSync("/out/browser-terminal.txt", text);
    say(/torcheck: this is Tor/.test(text), "torcheck in the tile says Tor");
    say(/Good signature|installed in|is installed/.test(text) && !/DOES NOT VERIFY/.test(text), "Tor Browser's signature verified and it was installed", one(text));
    say(wins.length > 0, "Tor Browser opened a window", `${wins.length} window(s), app id ${JSON.stringify([...new Set(wins)])}, after ${((Date.now() - t1) / 1000).toFixed(0)} s`);
    if (!wins.length) {
      const d = await sh("pgrep -fa '[f]irefox' | cut -c1-120 | head -3; echo \"wayland=$WAYLAND_DISPLAY\"; ls ~/tor-browser/Browser 2>/dev/null | head -5 | tr '\n' ' '", 30);
      console.log(`      diagnosis: ${one(d.out || d.err)}`);
    }
    await sleep(45000);
    await shot("tor-browser");
    let r = await sh("pgrep -fa '[T]orBrowser/Tor/tor' | head -2; echo n=$(pgrep -fc '[T]orBrowser/Tor/tor')");
    say(/n=0/.test(r.out), "no bundled Tor runs inside the VM (no Tor over Tor)", one(r.out));
    r = await sh("pgrep -fc 'tor-browser/Browser/[f]irefox' ; tr '\\0' '\\n' < /proc/$(pgrep -f 'tor-browser/Browser/[f]irefox' | head -1)/environ 2>/dev/null | grep '^TOR_PROVIDER='");
    say(/TOR_PROVIDER=none/.test(r.out), "Tor Browser runs with its own Tor disabled", one(r.out));
  }
  await page.evaluate(() => window.KW.sync?.({ timeout: 20000 })).catch(() => {});
} catch (e) {
  say(false, "driver error", String(e?.message ?? e).slice(0, 200));
  await shot("error");
} finally {
  await ctx.close().catch(() => {});
}
process.exit(fail ? 1 : 0);
