// cn-torvm: the "Tor Browser" tile. The VM's network is Tor from the first
// boot (the page's Wisp proxy can only hand connections to a Tor client).
// This tile installs and starts the one browser this VM is meant to run:
// the official Tor Browser for aarch64, downloaded over Tor, verified
// against the signing key baked into this page, and pointed at the stack's
// Tor instead of starting a second one. Clicking it again just starts the
// browser.
// The guest files are plain files in ./guest (Vite's ?raw). torbrowser.sh
// and tor.keyring.b64 are written by the image build (page/Dockerfile).
import type { TerminalApp } from "../types.ts";
import about from "./guest/ABOUT?raw";
import keyring from "./guest/tor.keyring.b64?raw";
import deps from "./guest/torvm-deps.sh?raw";
import install from "./guest/torvm-install.sh?raw";
import launch from "./guest/torbrowser.sh?raw";
import check from "./guest/torcheck.sh?raw";

export default {
	id: "tor",
	title: "Tor Browser",
	desc: "Install (once) and start the official Tor Browser on this VM's Tor-only network",
	// An onion: three nested rings.
	icon: { svg: '<g fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round"><circle cx="12" cy="13" r="8"/><circle cx="12" cy="13" r="4.5"/><circle cx="12" cy="13" r="1.2" fill="currentColor"/><path d="M12 5V2.5"/></g>' },
	colors: ["#7d4698", "#2e1a47"],
	needs: { net: true, wayland: true },
	// The app ids Tor Browser's windows may carry (matched in any case).
	waylandIds: ["tor browser", "tor-browser", "torbrowser", "org.torproject.torbrowser"],
	files: {
		"ABOUT": about,
		"/usr/share/torvm/tor.keyring.b64": keyring,
		"/usr/local/sbin/torvm-deps": { content: deps, mode: 0o755 },
		"/usr/local/bin/torvm-install": { content: install, mode: 0o755 },
		"/usr/local/bin/torbrowser": { content: launch, mode: 0o755 },
		"/usr/local/bin/torcheck": { content: check, mode: 0o755 },
	},
	packages: { debian: ["curl", "ca-certificates", "gpgv", "xz-utils", "procps"] },
	commands: ["cat ABOUT", "torcheck", "$SUDO /usr/local/sbin/torvm-deps", "torvm-install", "torbrowser"],
} satisfies TerminalApp;
