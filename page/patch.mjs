// cn-torvm: the edits to upstream's page, applied in the image build after
// page/app was copied to web/src/apps/tor/. The Tor VM's page must have no
// way to reach anything but its own origin, and the VM no bridge into the
// operator's computer beyond screen, keyboard, mouse and sound. Upstream's
// page is built for the opposite (a showcase of what a browser VM can
// touch), so each bridge is closed here, at build time.
//
// Each edit names the exact text it expects and must match exactly once:
// when upstream moves, the build stops here with the edit's name instead of
// shipping a page that silently kept a bridge open.
import { readFileSync, writeFileSync } from "node:fs";

function edit(file, name, find, replace) {
	const src = readFileSync(file, "utf8");
	const hits = typeof find === "string" ? src.split(find).length - 1 : (src.match(new RegExp(find.source, find.flags.replace("g", "") + "g")) ?? []).length;
	if (hits !== 1) {
		console.error(`[patch] ${name}: expected 1 match in ${file}, found ${hits}. Upstream changed; update page/patch.mjs.`);
		process.exit(1);
	}
	writeFileSync(file, src.replace(find, replace));
	console.log(`[patch] ${name}: ok`);
}
const S = "web/src/";

// ── the network: this origin's Tor proxy, and nothing configurable ──────────
// No fetch() routes: upstream answers some of the guest's plain-HTTP requests
// with the BROWSER's own fetch() to a mirror, i.e. from the operator's real
// address, outside Tor.
edit(S + "config.ts", "no fetch routes",
	/export const DEFAULT_ROUTES: Readonly<Record<string, string>> = Object\.freeze\(\{[\s\S]*?\n\}\);/,
	"export const DEFAULT_ROUTES: Readonly<Record<string, string>> = Object.freeze({});");
// ?wisp= and the saved setting could point the VM's network at another proxy.
edit(S + "config.ts", "the proxy cannot be changed",
	'const wisp = wispParam && wispParam !== "0" ? wispParam.split(",").map((s) => s.trim()).filter(Boolean) : null;',
	"const wisp = null;");
// The page can join a tailnet from the browser (WebSockets to a control
// server and relays): a second network beside Tor.
edit(S + "config.ts", "no tailnet client",
	'const tailscaleParam = params.get("tailscale") === "1";',
	"const tailscaleParam = false;");
// ...and a link with ?tailscale=1 must not even offer it ("Enable and reboot").
edit(S + "config.ts", "no offer to join a tailnet",
	"if (tsOn(params) && TS_GUARDED.some((k) => url.has(k)) && ",
	"if (false && tsOn(params) && TS_GUARDED.some((k) => url.has(k)) && ");

// ── devices of the operator's computer ───────────────────────────────────────
edit(S + "config.ts", "no microphone",
	'mic: params.get("mic") !== "0" && params.get("sound") !== "0",', "mic: false,");
edit(S + "config.ts", "no camera",
	'cam: params.get("cam") !== "0",', "cam: false,");
// Video decoding on the host (WebCodecs) for the guest.
edit(S + "config.ts", "no host video decoding",
	/\bva: url\.get\("va"\) !== "0" && [^\n]*: false,\n/, "va: false,\n");
edit(S + "boot.ts", "no serial ports", "\t\t\tserial: true,", "\t\t\tserial: false,");
edit(S + "boot.ts", "no bluetooth", "\t\t\tbluetooth: true,", "\t\t\tbluetooth: false,");
edit(S + "boot.ts", "no usb", "\t\t\tusb: true,", "\t\t\tusb: false,");

// ── the guest reaching into the operator's browser ───────────────────────────
// The guest's `open` / `xdg-open` open a URL in a NEW TAB OF THE REAL BROWSER
// after one confirm click: a clearnet request from the operator's address.
edit(S + "boot.ts", "the guest cannot open browser tabs",
	'for (const name of ["open", "xdg-open"])', "for (const name of [] as string[])");
// The "preview" shows pages served by the guest inside this page's origin.
// (front/nginx also answers 404 for its service worker and /vm/.)
edit(S + "preview.ts", "no guest preview",
	"export const previewSupported = swSupported;", "export const previewSupported = (): boolean => false;");
// Text copied in a guest app is not written to the operator's clipboard
// (pasting INTO the VM still works).
edit(S + "wayland/copyout.ts", "nothing is copied out",
	"if (textMimes.includes(mime) && (await selectedFiles(engine, read)).length) return new Uint8Array(0);",
	"if (textMimes.includes(mime)) return new Uint8Array(0);");

// ── what stays in the browser's storage, and what the page fetches ───────────
// Auto-suspend writes a snapshot of the VM's memory (Tor Browser's included)
// into the browser's storage; upstream turns it on by default on phones.
edit(S + "autosuspend.ts", "no automatic memory snapshots",
	"(mobile ? AUTO_SUSPEND_NOW : AUTO_SUSPEND_OFF)", "(mobile ? AUTO_SUSPEND_OFF : AUTO_SUSPEND_OFF)");
// The default wallpaper is a photo fetched from a third party on every load.
edit(S + "desktop.ts", "built-in wallpaper by default",
	'export const DEFAULT_PREFS: Prefs = { wallpaper: { kind: "random" },', 'export const DEFAULT_PREFS: Prefs = { wallpaper: { kind: "default" },');
edit(S + "desktop.ts", "built-in wallpaper as the fallback",
	'\tlet wallpaper: Wallpaper = { kind: "random" };', '\tlet wallpaper: Wallpaper = { kind: "default" };');

// ── the launcher: the page's own apps and Tor Browser, nothing else ─────────
// Upstream's catalogue installs other browsers, games and servers, some from
// mirrors the page itself would fetch. The Docs app is an iframe to another
// site.
edit(S + "apps/index.ts", "import the Tor group",
	'import agents from "./agents/index.ts";', 'import tor from "./tor/index.ts";');
edit(S + "apps/index.ts", "only the system group and Tor",
	"[system, agents, tools, runtimes, servers, linux, browsers, desktop, games, media, gl]", "[system, tor]");
edit(S + "apps/system/index.ts", "no Docs app",
	"[terminal, browser, settings, system, docs]", "[terminal, browser, settings, system]");
edit(S + "wm.ts", "the Dock",
	'pins: { defaults: ["terminal", "settings", "docs"], later: ["docs"] }',
	'pins: { defaults: ["terminal", "tor", "settings"], later: ["tor"] }');

// ── a strict Content-Security-Policy needs no inline script ─────────────────
// front/nginx sends `script-src 'self' 'wasm-unsafe-eval'`. The page has one
// inline script (the early error screen) and one inline handler; both move
// to /early.js.
{
	const file = "web/index.html";
	let html = readFileSync(file, "utf8");
	const m = html.match(/<script>\n([\s\S]*?)<\/script>\n/g) ?? [];
	if (m.length !== 1) { console.error(`[patch] inline script: expected 1 in ${file}, found ${m.length}`); process.exit(1); }
	const body = m[0].replace(/^<script>\n/, "").replace(/<\/script>\n$/, "");
	writeFileSync("web/public/early.js", body + '\ndocument.addEventListener("click", function (e) { var t = e.target; if (t && t.closest && t.closest("[data-reload]")) location.reload(); });\n');
	html = html.replace(m[0], '<script src="/early.js"></script>\n');
	writeFileSync(file, html);
	console.log("[patch] inline script moved to /early.js: ok");
}
edit("web/index.html", "no inline handler", 'onclick="location.reload()"', "data-reload");

// ── it must be obvious which VM this is ──────────────────────────────────────
edit("web/index.html", "page title", "<title>unkernel</title>", "<title>Tor VM</title>");
edit("web/public/manifest.webmanifest", "app name", '"name": "unkernel",', '"name": "Tor VM",');
edit("web/public/manifest.webmanifest", "app short name", '"short_name": "unkernel",', '"short_name": "Tor VM",');
