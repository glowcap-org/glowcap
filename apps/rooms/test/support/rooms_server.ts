// The harness every rooms server test runs on.
//
// Each test gets a server of its own on a free port and a runtime scope that
// closes what it opened, because these tests bind real loopback sockets and a
// leaked one fails whichever test runs next rather than the one that leaked it.
// All scenarios start the installed Rust server. The build owns that prerequisite.

import { designatorHostPort, type Host, type Runtime, type Session, TRANSPORT_TCP } from "@glowcap/runtime";
import { Reachability } from "@glowcap/iroh";

import { dial as dialWithRuntime, roomsHost, roomsLocator } from "../../lib/peer/locator.ts";
import { roomsSturdyrefLocator } from "./sturdyref.ts";
import { isUriLocator } from "../../lib/doors.ts";
import { roomsIdentityDoors } from "./routes.ts";
import { cleartextOf, openRoomsRuntime } from "../../lib/peer/runtime.ts";
import { assert } from "../assert.ts";
import { drainStdout, readAnnounced, readAnnouncedPort } from "./announce.ts";
import { spawnOwned, stopOwned } from "./children.ts";
import { ROOT, SERVER } from "./paths.ts";
import { delay } from "./wait.ts";

export class TestRuntimeScope {
	readonly #byHost = new Map<Host, Promise<Runtime>>();
	readonly #runtimes = new Set<Runtime>();

	async dial(locator: string, host = roomsHost()): Promise<Session> {
		let pending = this.#byHost.get(host);
		if (pending === undefined) {
			pending = openRoomsRuntime({
				host,
				cleartext: cleartextOf(locator),
				iroh: isUriLocator(locator) ? { reachability: Reachability.Direct } : undefined,
			});
			this.#byHost.set(host, pending);
		}
		const runtime = await pending;
		this.#runtimes.add(runtime);
		return await dialWithRuntime(locator, runtime);
	}

	async close(): Promise<void> {
		for (const runtime of [...this.#runtimes].reverse()) await runtime.close();
		this.#runtimes.clear();
		this.#byHost.clear();
	}
}

let activeRuntimeScope: TestRuntimeScope | null = null;

export function roomsTest(
	name: string,
	run: (context: Deno.TestContext) => void | Promise<void>,
): void {
	Deno.test(name, async (context) => {
		const scope = new TestRuntimeScope();
		activeRuntimeScope = scope;
		try {
			await run(context);
		} finally {
			activeRuntimeScope = null;
			await scope.close();
		}
	});
}

export function dial(locator: string, host?: Host): Promise<Session> {
	if (activeRuntimeScope === null) throw new Error("rooms test dial used outside a test scope");
	return activeRuntimeScope.dial(locator, host);
}

/** The port a server started with `--port=0` bound, read from its announcement.
 * The rest of its stdout is drained, so a caller reads no stdout of its own. */
export async function readPort(proc: Deno.ChildProcess): Promise<number> {
	const port = await readAnnouncedPort(proc, { token: "ROOMS-SERVER-LISTENING", who: "rooms server" });
	drainStdout(proc);
	return port;
}

/** A server that means no durable state. `spawnOwned` keeps the pane's live
 * `GLOWCAP_ROOMS_STATE` away from it. */
export async function withServer(fn: (port: number) => Promise<void>): Promise<void> {
	const proc = spawnOwned(SERVER, {
		args: ["--transport=tcp", "--port=0"],
		cwd: ROOT,
		stdout: "piped",
		stderr: "piped",
	});
	try {
		await fn(await readPort(proc));
	} finally {
		await stopOwned(proc);
	}
}

/** A server that holds the peering capability, with the link it saved for it.
 * Its state is a directory of its own, removed when `fn` returns. */
export async function withPeeringServer(
	fn: (port: number, swiss: string) => Promise<void>,
): Promise<void> {
	const state = await Deno.makeTempDir();
	const proc = spawnOwned(SERVER, {
		args: ["--transport=tcp", "--port=0", "--capabilities=peering"],
		cwd: ROOT,
		env: { GLOWCAP_ROOMS_STATE: state },
		stdout: "piped",
		stderr: "piped",
	});
	try {
		const port = await readPort(proc);
		const swiss = (await Deno.readTextFile(`${state}/peering`)).trim();
		assert(swiss.length > 0, "the peering server did not persist its swiss");
		await fn(port, swiss);
	} finally {
		await stopOwned(proc);
		await Deno.remove(state, { recursive: true });
	}
}

/** Wait until the Rooms front on `port` answers `/locator` with a locator, and
 * return it trimmed. The front answers only once the room it supervises has
 * announced, so this is the one probe that means "serving and useful". `who`
 * names the front in the sentence a timeout reports. Each probe is bounded by
 * what is left of `withinMs`, so a front that accepts and never answers fails
 * on time. */
export async function roomLocator(port: number, who = "rooms-web", withinMs = 20_000): Promise<string> {
	const deadline = Date.now() + withinMs;
	while (Date.now() < deadline) {
		try {
			const res = await fetch(`http://127.0.0.1:${port}/locator`, {
				signal: AbortSignal.timeout(Math.max(1, deadline - Date.now())),
			});
			const said = (await res.text()).trim();
			if (res.status === 200 && said.length > 0) return said;
		} catch {
			// not up, the room has not announced yet, or this probe ran out of time
		}
		await delay(50);
	}
	throw new Error(`${who} did not answer with a room locator within ${withinMs} ms`);
}

/** The TCP port of the room the front on `httpPort` supervises, read from the
 * locator it serves. A front started with room port 0 learns it there, and a
 * second front that attaches to the room is handed it. A front with declared
 * listeners serves an identity route, whose tcp door carries the port. */
export async function roomPortOf(httpPort: number, who = "rooms-web"): Promise<number> {
	const served = await roomLocator(httpPort, who);
	const door = roomsIdentityDoors(roomsLocator(served)).find((door) => door.transport === TRANSPORT_TCP);
	if (door === undefined) throw new Error(`${who} serves a locator with no tcp door: ${served}`);
	return designatorHostPort(door.designator).port;
}

/** The TCP port a session process announced in its sturdyref. */
export function sturdyrefPort(sturdyref: string): number {
	return designatorHostPort(roomsSturdyrefLocator(sturdyref).designator).port;
}

/** Wait until `rooms-web` answers `/locator` on `port`, or throw. */
export async function waitForHttp(port: number): Promise<void> {
	await roomLocator(port);
}

/** Restart a stateful server on the port it held before. The number comes from
 * the caller's explicit allocation. The one collision seen in practice is our
 * own predecessor's teardown finishing. Exactly the
 * "already in use" refusal retries on a short clock. Any other failure, and
 * exhaustion, stay loud. */
export async function restartStatefulServer(
	port: number,
	stateDirectory: string,
	serverArgs: readonly string[] = [],
): Promise<Deno.ChildProcess> {
	let last = "";
	for (let attempt = 0; attempt < 6; attempt++) {
		if (attempt > 0) await delay(150);
		const proc = startStatefulServer(port, stateDirectory, serverArgs);
		try {
			await readPort(proc);
			return proc;
		} catch (refused) {
			// The attempt that failed still owns whatever it managed to bind, so it
			// goes before the next one rather than waiting for the end of the run.
			await stopOwned(proc);
			last = refused instanceof Error ? refused.message : String(refused);
			if (!last.includes("already in use")) throw refused;
		}
	}
	throw new Error(`rooms server could not rebind ${port} after retries: ${last}`);
}

export function startStatefulServer(
	port: number,
	stateDirectory: string,
	serverArgs: readonly string[] = [],
): Deno.ChildProcess {
	return spawnOwned(SERVER, {
		args: ["--transport=tcp", `--port=${port}`, ...serverArgs],
		cwd: ROOT,
		env: { GLOWCAP_ROOMS_STATE: stateDirectory },
		stdout: "piped",
		stderr: "piped",
	});
}

/** Read the server's announce token: a TCP port or a dialable transport URI. */
export function readAnnounce(proc: Deno.ChildProcess, withinMs = 10_000): Promise<string> {
	return readAnnounced(proc, { token: "ROOMS-SERVER-LISTENING", who: "rooms server", withinMs });
}
