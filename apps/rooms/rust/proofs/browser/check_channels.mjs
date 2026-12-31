import assert from "node:assert/strict";
import { fileURLToPath } from "node:url";

import { checkRtcPeers } from "./check_rtc_peers.mjs";
import { snippet } from "./assets.mjs";
import { managedSharing } from "./managed_sharing.mjs";
import { managedRooms } from "./managed_rooms.mjs";
import { managedApplication } from "./managed_entry.mjs";

const repository = new URL("../../../../../", import.meta.url);
const local = (path) => fileURLToPath(new URL(path, repository));

async function evaluate(page, action, argument) {
	let timer;
	try {
		return await Promise.race([
			page.evaluate(action, argument),
			new Promise((_, reject) => {
				timer = setTimeout(() => reject(new Error("browser channel scenario timed out")), 15_000);
			}),
		]);
	} finally {
		clearTimeout(timer);
	}
}

async function readyBase(stdout) {
	const decoder = new TextDecoder();
	let pending = "";
	let address;
	for await (const chunk of stdout) {
		pending += decoder.decode(chunk, { stream: true });
		let newline;
		while ((newline = pending.indexOf("\n")) >= 0) {
			const line = pending.slice(0, newline).trim();
			pending = pending.slice(newline + 1);
			const match = /^web ui\s+http:\/\/localhost:(\d+)$/.exec(line);
			if (match) address = `http://127.0.0.1:${match[1]}`;
			if (line === "rooms: ready") {
				assert(address);
				return address;
			}
		}
	}
	throw new Error("rooms-web exited before readiness");
}

// Exercise the executable users start: it supervises the Rooms directory and
// relays this Wasm client's WebSocket bytes. Deno drives the proof but carries
// no application traffic.
export async function checkChannels(
	page,
	{ script, wasm, root, moduleName = "rooms_contract_proofs" },
	transport = "tcp",
	managed = null,
) {
	const environment = Object.fromEntries(
		Object.entries(Deno.env.toObject()).filter(([key]) =>
			!key.startsWith("GLOWCAP_ROOMS_") && !key.startsWith("GLOWCAP_RELAY_") && key !== "LD_LIBRARY_PATH" &&
			key !== "DYLD_LIBRARY_PATH"
		),
	);
	// Controlled same-host RTC needs no external STUN or TURN service. This also
	// exercises the deployment's explicit empty ICE configuration through Rust.
	environment.GLOWCAP_ROOMS_ICE_SERVERS = "";
	const child = new Deno.Command(Deno.env.get("GLOWCAP_ROOMS_WEB_TEST_BIN") ?? local("zig-out/libexec/rooms-web"), {
		args: [
			// The HTTP port, then the listener options this transport reads.
			"0",
			...(transport === "iroh" ? ["--reachability=direct"] : ["0"]),
			`--transport=${transport}`,
			"--no-browser-assets",
			`--server=${Deno.env.get("GLOWCAP_ROOMS_SERVER_TEST_BIN") ?? local("zig-out/libexec/rooms-server")}`,
			...(managed === "rooms" || (managed === null && transport === "tcp") ? ["--history"] : []),
		],
		clearEnv: true,
		env: environment,
		stdin: "null",
		stdout: "piped",
		stderr: "inherit",
	}).spawn();
	const exited = child.status;
	let timer;
	try {
		const base = await Promise.race([
			readyBase(child.stdout),
			new Promise((_, reject) => {
				timer = setTimeout(() => reject(new Error("Rooms web startup timed out")), 15_000);
			}),
		]);
		clearTimeout(timer);
		const response = await fetch(`${base}/locator`);
		assert(response.ok);
		const advertised = (await response.text()).trim();
		// The forwarding seam takes a concrete locator. The directory may
		// advertise iroh alongside its sealed Noise door under the same key.
		const identity = new URL(advertised);
		let location = advertised;
		if (transport === "iroh" && identity.hostname.endsWith(".id")) {
			const address = identity.hostname.replace(/\.id$/, ".iroh");
			location = identity.searchParams.get("via")?.split("|").find((door) => new URL(door).hostname === address);
			assert(location, "the directory advertised no same-key iroh door");
		}
		const url = `${base.replace(/^http/, "ws")}/relay?target=${encodeURIComponent(location)}`;
		if (managed === null) {
			await evaluate(page, async ({ url, location }) => {
				const binding = await import("/rooms_contract_proofs.js");
				const socket = new WebSocket(url);
				try {
					await binding.rooms_browser_websocket_refusal(socket, location);
					if (
						socket.onmessage !== null || socket.onclose !== null || socket.onerror !== null ||
						socket.onopen !== null
					) {
						throw new Error("rejected WebSocket retained Rust callbacks");
					}
				} finally {
					socket.close();
				}
			}, { url, location });
		}
		// Use the Rooms application's origin, preserving its relay origin
		// enforcement. Load a real response so Chromium records its loopback
		// address space; a synthetic document loses that network provenance.
		await page.route(
			`${base}/${moduleName}.js`,
			(route) => route.fulfill({ contentType: "text/javascript", body: script }),
		);
		await page.route(
			`${base}/${moduleName}_bg.wasm`,
			(route) => route.fulfill({ contentType: "application/wasm", body: wasm }),
		);
		await page.route(`${base}/snippets/**`, async (route) => {
			const path = new URL(route.request().url()).pathname;
			await route.fulfill({ contentType: "text/javascript", body: await snippet(root, path) });
		});
		for (const name of ["managed_direct", "managed_retention", "managed_room_posts"]) {
			const body = await Deno.readTextFile(new URL(`./${name}.mjs`, import.meta.url));
			await page.route(`${base}/${name}.mjs`, (route) => route.fulfill({ contentType: "text/javascript", body }));
		}
		await page.goto(`${base}/locator`);
		if (managed === "entry") {
			const tab = crypto.randomUUID();
			for (const reopening of [false, true]) {
				if (reopening) await page.reload();
				await evaluate(page, async ({ source, tab, reopening, moduleName }) => {
					const binding = await import(`/${moduleName}.js`);
					await binding.default();
					await Function(`return (${source})`)()(binding, tab, reopening);
				}, { source: managedApplication.toString(), tab, reopening, moduleName });
			}
			return;
		}
		if (managed !== null) {
			await evaluate(page, managed === "rooms" ? managedRooms : managedSharing, {
				location,
				moduleUrl: `/${moduleName}.js`,
			});
			return;
		}
		await evaluate(page, runtimeContract, { location });
		if (transport !== "tcp") return;
		await evaluate(page, managedSharing);
		await evaluate(page, managedRooms, { location });
		await evaluate(page, relayContract, { base });
		await evaluate(page, checkRtcPeers);
		await evaluate(page, async ({ url, location }) => {
			const binding = await import("/rooms_contract_proofs.js");
			await binding.rooms_browser_signaling_contract(url, location);
			await binding.rooms_browser_signaling_cancel_contract(url, location);
		}, { url, location });
		await evaluate(page, async () => {
			const binding = await import("/rooms_contract_proofs.js");
			const first = new RTCPeerConnection({ iceServers: [] });
			const second = new RTCPeerConnection({ iceServers: [] });
			try {
				const left = first.createDataChannel("captp");
				const received = new Promise((resolve) => {
					second.ondatachannel = (event) => resolve(event.channel);
				});
				// Gather into the SDP before exchange: no detached candidate tasks
				// or swallowed addIceCandidate errors in the controlled local peer.
				const gather = async (peer) => {
					if (peer.iceGatheringState === "complete") return;
					await new Promise((resolve) => {
						peer.onicegatheringstatechange = () => {
							if (peer.iceGatheringState === "complete") {
								peer.onicegatheringstatechange = null;
								resolve();
							}
						};
					});
				};
				await first.setLocalDescription(await first.createOffer());
				await gather(first);
				await second.setRemoteDescription(first.localDescription);
				await second.setLocalDescription(await second.createAnswer());
				await gather(second);
				await first.setRemoteDescription(second.localDescription);
				const right = await received;
				// Observe real browser deliveries without exposing adapter queues or
				// adding production Host hooks. These totals are wire observations,
				// not a claim about the adapter's maximum queued bytes.
				let messages = 0, bytes = 0, errors = 0, invalidMessages = 0;
				const message = (event) => {
					if (!(event.data instanceof ArrayBuffer)) {
						invalidMessages++;
						return;
					}
					messages++;
					bytes += event.data.byteLength;
				};
				const error = () => errors++;
				for (const channel of [left, right]) {
					channel.addEventListener("message", message);
					channel.addEventListener("error", error);
				}
				let memory;
				try {
					memory = JSON.parse(await binding.rooms_browser_rtc_contract(left, right));
				} finally {
					for (const channel of [left, right]) {
						channel.removeEventListener("message", message);
						channel.removeEventListener("error", error);
					}
				}
				if (
					!memory.recovered || memory.sessionsHeld < 1 || memory.sessionsEnded !== 0 ||
					memory.observedPeakHostBytes > memory.limitBytes || errors !== 0 || invalidMessages !== 0 ||
					messages < memory.calls || bytes < memory.payloadBytes
				) {
					throw new Error(`browser memory recovery evidence incomplete: ${JSON.stringify({ memory, messages, bytes, errors })}`);
				}
				console.log(`Browser Host memory recovery: ${JSON.stringify({ ...memory, receivedMessages: messages, receivedBytes: bytes })}`);
				for (const channel of [left, right]) {
					if (
						channel.readyState !== "closed" || channel.onmessage !== null || channel.onclose !== null ||
						channel.onerror !== null || channel.onopen !== null || channel.onbufferedamountlow !== null
					) {
						throw new Error("Rust Host retired before RTCDataChannel callbacks and channel");
					}
				}
			} finally {
				first.close();
				second.close();
			}
		});
	} finally {
		clearTimeout(timer);
		child.kill("SIGTERM");
		const kill = setTimeout(() => child.kill("SIGKILL"), 10_000);
		try {
			const status = await exited;
			assert(status.success, `Rooms web shutdown failed (${status.signal ?? status.code})`);
		} finally {
			clearTimeout(kill);
		}
	}
}

async function runtimeContract({ location }) {
	const binding = await import("/rooms_contract_proofs.js");
	await binding.default();
	const Original = globalThis.WebSocket;
	const sockets = [];
	globalThis.WebSocket = class extends Original {
		constructor(...args) {
			super(...args);
			sockets.push(this);
		}
	};
	try {
		await binding.rooms_browser_websocket_contract(location);
		if (!sockets.length) throw new Error("Runtime did not create a WebSocket");
		for (const socket of sockets) {
			if (
				socket.readyState !== Original.CLOSED || socket.onmessage !== null || socket.onclose !== null ||
				socket.onerror !== null || socket.onopen !== null
			) {
				throw new Error("Rust Runtime retired before its WebSocket and callbacks");
			}
		}
	} finally {
		globalThis.WebSocket = Original;
		for (const socket of sockets) socket.close();
	}
}

async function relayContract({ base }) {
	const binding = await import("/rooms_contract_proofs.js");
	binding.rooms_browser_relay_routes_contract();
	const Original = globalThis.WebSocket;
	for (const profile of ["keyed-relay", "noise-relay"]) {
		const sockets = [];
		let admitted;
		const ready = new Promise((resolve) => {
			admitted = resolve;
		});
		globalThis.WebSocket = class extends Original {
			constructor(...args) {
				super(...args);
				sockets.push(this);
				if (new URL(args[0]).pathname === "/register") {
					this.addEventListener("open", admitted, { once: true });
				}
			}
		};
		try {
			const origin = base.replace(/^http/, "ws");
			await binding.rooms_browser_relay_contract(`${origin}/relay`, `${origin}/register`, profile, ready);
			for (const socket of sockets) {
				if (
					socket.readyState !== Original.CLOSED || socket.onmessage !== null || socket.onclose !== null ||
					socket.onerror !== null || socket.onopen !== null
				) {
					throw new Error("Rust relay left its socket or callbacks live");
				}
			}
		} finally {
			globalThis.WebSocket = Original;
			for (const socket of sockets) socket.close();
		}
	}
}
