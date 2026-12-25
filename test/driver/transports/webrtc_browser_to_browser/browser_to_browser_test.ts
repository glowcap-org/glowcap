// The WebRTC browser-to-browser proof (ADR-0035). Two real headless Chromium
// contexts each run `@glowcap/web` (the wasm Host) and `@glowcap/webrtc`. The
// offerer dials the answerer's key through the WebRTC connector, the answerer
// accepts through the WebRTC listener, and the two hold a keyed OCapN session
// over a direct DataChannel. The answerer checks that the session names the
// offerer's key. The signaling relay here forwards opaque strings between the
// tabs and stays out of the byte path. It stands in for the room a deployment
// signals through (`webrtc-signaling-captp` proves that over CapTP), so the
// proof needs no room and no cargo.
//
// Each peer runs in its own browser process. Once they have greeted, the
// answerer's process is killed, and the offerer's session must end with a lost
// connection, never as a stream its partner ended in order.
//
// Needs deno, the wasm module (`zig build wasm-host`), and a Playwright
// Chromium (the devcontainer image ships one; elsewhere
// `tools/check/playwright-preflight.sh` names the pinned version and how to get
// it). Run directly:
// `deno run --allow-all test/driver/transports/webrtc_browser_to_browser/browser_to_browser_test.ts`.

import { type Browser, type BrowserServer, chromium } from "playwright";
import { bundleProbe } from "../../../../bindings/ts/web/test/support.ts";
import { fail } from "../../../../bindings/ts/test/assert.ts";

const PROBE = new URL("./probe.ts", import.meta.url).pathname;
const WASM = new URL("../../../../zig-out/wasm/glowcap_host.wasm", import.meta.url);
// A byte-transparent signaling relay for exactly two peers: it forwards every
// message from one role to the other, buffering for a role that has not yet
// connected so no early identity or offer is lost. It never parses a payload.
class SignalRelay {
	#sockets: Record<string, WebSocket | null> = { offerer: null, answerer: null };
	#pending: Record<string, string[]> = { offerer: [], answerer: [] };

	join(role: string, socket: WebSocket): void {
		const other = role === "offerer" ? "answerer" : "offerer";
		this.#sockets[role] = socket;
		socket.onmessage = (ev) => this.#forward(other, ev.data as string);
		socket.onclose = () => {
			if (this.#sockets[role] === socket) this.#sockets[role] = null;
		};
		for (const line of this.#pending[role].splice(0)) socket.send(line);
	}

	#forward(to: string, line: string): void {
		const target = this.#sockets[to];
		if (target && target.readyState === WebSocket.OPEN) target.send(line);
		else this.#pending[to].push(line);
	}
}

const deadline = setTimeout(() => fail("browser-to-browser scenario timed out after 110s"), 110_000);

const assetServer = new AbortController();
const browsers: Browser[] = [];
let answererProcess: BrowserServer | null = null;
try {
	const probeJs = await bundleProbe(PROBE);
	const wasmBytes = await Deno.readFile(WASM);
	const page = `<!doctype html><meta charset=utf-8><title>webrtc browser-to-browser probe</title>` +
		`<pre id=status>connecting…</pre><script type=module>${probeJs}</script>`;

	const relay = new SignalRelay();
	const pageServer = Deno.serve({ port: 0, signal: assetServer.signal }, (req) => {
		const url = new URL(req.url);
		if (url.pathname === "/signal") {
			const role = url.searchParams.get("role") ?? "offerer";
			const { socket, response } = Deno.upgradeWebSocket(req);
			socket.onopen = () => relay.join(role, socket);
			return response;
		}
		if (url.pathname === "/glowcap_host.wasm") {
			return new Response(wasmBytes, { headers: { "content-type": "application/wasm" } });
		}
		return new Response(page, { headers: { "content-type": "text/html; charset=utf-8" } });
	});
	const pagePort = pageServer.addr.port;

	const launch = {
		args: [
			"--no-sandbox",
			// Force raw host-IP candidates instead of Chromium's privacy mDNS names,
			// so the two browsers pair on loopback.
			"--disable-features=WebRtcHideLocalIpsWithMdns",
		],
	};
	answererProcess = await chromium.launchServer(launch);
	const answererBrowser = await chromium.connect(answererProcess.wsEndpoint());
	const offererBrowser = await chromium.launch(launch);
	browsers.push(answererBrowser, offererBrowser);

	const openTab = async (role: string, browser: Browser) => {
		const context = await browser.newContext();
		const tab = await context.newPage();
		tab.on("console", (m) => console.error(`  [${role}]`, m.text()));
		tab.on("pageerror", (e) => console.error(`  [${role} error]`, e.message));
		await tab.goto(`http://127.0.0.1:${pagePort}/?role=${role}`);
		return tab;
	};

	// The answerer opens first so it registers its identity and publishes the
	// greeter before the offerer's offer arrives (the relay buffers regardless).
	const answerer = await openTab("answerer", answererBrowser);
	const offerer = await openTab("offerer", offererBrowser);

	// Each tab settles its own verdict. Watch both, so a failure on either side
	// is reported as soon as it happens instead of as the other side's timeout.
	type Verdict = { ok: boolean; reason?: string };
	const verdictOf = (tab: typeof offerer) =>
		tab.evaluate(() => (globalThis as { __verdict: Promise<Verdict> }).__verdict) as Promise<Verdict>;
	const answered = verdictOf(answerer).then((v) => {
		if (!v.ok) fail(`the answerer browser did not accept the keyed session: ${v.reason ?? "(none)"}`);
		return v;
	});
	const greeted = await verdictOf(offerer);
	if (!greeted.ok) fail(`the offerer browser did not greet the answerer browser: ${greeted.reason ?? "(none)"}`);
	// Confirm the answerer accepted, so both directions of the keyed session are
	// proven, not just the offerer's receive.
	await answered;

	// The answerer's browser dies without a word. Only the offerer's ICE agent
	// can tell, and what it concludes must reach the session as a failure.
	type Ending = { failed: boolean; reason: string };
	const ending = offerer.evaluate(() => (globalThis as { __ending: Promise<Ending> }).__ending) as Promise<Ending>;
	await answererProcess.kill();
	const ended = await ending;
	if (!ended.failed || !ended.reason.includes("connection to the peer was lost")) {
		fail(`the offerer's session did not end with its lost connection: ${ended.reason}`);
	}

	console.log(
		"PASS: two real headless Chromium peers brought up a direct WebRTC DataChannel, " +
			"the signaling host out of the byte path, and held a keyed OCapN session over it " +
			"(the answerer's listener accepted the offerer by its key, and the offerer dialed and greeted), " +
			`and the offerer's session ended with its lost connection once the answerer's browser was killed (${ended.reason})`,
	);
} finally {
	clearTimeout(deadline);
	assetServer.abort();
	// best-effort: the proof has its verdict, and the answerer's browser is already gone.
	for (const browser of browsers) await browser.close().catch(() => {});
	// best-effort: a process the proof already killed has nothing left to stop.
	if (answererProcess) await answererProcess.kill().catch(() => {});
}
Deno.exit(0);
