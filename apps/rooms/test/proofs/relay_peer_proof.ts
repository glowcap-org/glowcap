import { spawnWeb, webPort } from "../support/web_front.ts";
// The rooms browser-peer proof:
// a wasm browser peer drives the real room-directory capabilities through
// rooms-web's `/relay` byte pipe, with no C library loaded anywhere in this process.
//
// This slice retires the one real risk in
// moving the browser onto the runtime. Like `bindings/ts/web/test/web_peer_test.ts`,
// it is its own process so the wasm adapter and any host runtime never share a
// module graph: this process loads ONLY `@glowcap/web`; the room server and
// rooms-web's relay run as child processes with their own library graphs. If this
// is green, the served-page work that remains (bundle the graph, swap the
// DOM wiring, delete the JSON bridge) is wiring over a proven mechanism.
//
// The trick is one line: the wasm binding dials by mapping a locator's
// host:port to a WebSocket URL (`wsUrl`), so pointing that at
// `ws://<web-host>/relay?target=host:port` sends the whole keyed OCapN session
// through the relay to the room's TCP socket. The browser peer holds the
// directory capability itself; the relay only moves bytes.

import * as tcp from "@glowcap/tcp";
import { init } from "@glowcap/web";
import { roomsHostOptions } from "../../lib/peer/profile.ts";
import { reapOwned } from "../support/children.ts";
import { roomPortOf } from "../support/rooms_server.ts";
import { fail } from "../support/fail.ts";

const ROOT = new URL("../../../../", import.meta.url).pathname;
const WASM = new URL("../../../../zig-out/wasm/glowcap_host.wasm", import.meta.url);

const deadline = setTimeout(() => fail("relay-peer scenario timed out after 30s"), 30_000);

const front = spawnWeb({
	args: ["--transport=tcp", "0"],
	cwd: ROOT,
	stdout: "piped",
	stderr: "inherit",
});
const httpPort = await webPort(front);

try {
	// Load the runtime over the wasm peer, dialing every locator through the
	// relay: host:port becomes ws://<web-host>/relay?target=host:port. It comes
	// before any other runtime use, because the first runtime call commits the
	// process to its adapter: a locator read here first would bind the host's FFI.
	const runtime = await init({
		wasm: await Deno.readFile(WASM),
		wsUrl: (host, port) => `ws://127.0.0.1:${httpPort}/relay?target=${host}:${port}`,
		...roomsHostOptions(),
	});

	try {
		const roomPort = await roomPortOf(httpPort);
		// A plain tcp locator to the room server, dialed through the relay. The
		// keyed handshake terminates inside the wasm session.
		const session = await runtime.connect(tcp.locator("127.0.0.1", roomPort));
		const serving = session.serve().catch(() => {});
		try {
			// The real room vocabulary, as a capability call from the wasm peer,
			// no JSON bridge in the path.
			const directory = await session.fetch("directory");
			const rooms = await session.send(directory, "list", []);
			if (!Array.isArray(rooms)) {
				fail(`directory list did not answer an array: ${JSON.stringify(rooms)}`);
			}
		} finally {
			await session.close();
			await serving;
		}
	} finally {
		await runtime.close();
	}

	console.log(
		"PASS: a wasm browser peer fetched the room directory and listed rooms " +
			"through rooms-web's /relay byte pipe (no dlopen, no JSON bridge)",
	);
} finally {
	clearTimeout(deadline);
	await reapOwned();
}
Deno.exit(0);
