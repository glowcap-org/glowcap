import { FakeWebSocket } from "../../test/fake_websocket.ts";
import { registerRendezvous, type RendezvousTransport } from "../rendezvous.ts";
import { TRANSPORT_CLEAR_KEYED_RELAY, TRANSPORT_NOISE_RELAY } from "../locator.ts";
import type { Locator } from "../locator.ts";
import { secondaryFailures } from "../errors.ts";
import { assert, assertRejects, rejects } from "../../test/assert.ts";

const DESIGNATOR = "ab".repeat(32);
const SEALED_DESIGNATOR = DESIGNATOR + "cd".repeat(32);

class FakeHost {
	advertised: Locator | null = null;
	bindingFailures: Array<{ operation: string; error: unknown }> = [];
	observerFailures: Array<{ operation: string; error: unknown }> = [];

	designator(): string {
		return DESIGNATOR;
	}

	sealedDesignator(): string {
		return SEALED_DESIGNATOR;
	}

	setAdvertisedLocator(locator: Locator): void {
		this.advertised = locator;
	}

	recordCallerlessBindingFailure(operation: string, error: unknown): void {
		this.bindingFailures.push({ operation, error });
	}

	recordCallerlessFailure(operation: string, error: unknown): void {
		this.observerFailures.push({ operation, error });
	}
}

function registration({
	transport = TRANSPORT_NOISE_RELAY,
	pool = 1,
	onError,
	serve = () => Promise.resolve(),
	host = new FakeHost(),
	sockets = [],
}: {
	transport?: RendezvousTransport;
	pool?: number;
	onError?: (err: unknown) => void;
	serve?: () => Promise<void>;
	host?: FakeHost;
	sockets?: FakeWebSocket[];
} = {}) {
	const handle = registerRendezvous(
		host,
		transport,
		{
			registerUrl: (id) => `wss://relay.example.test/register?id=${id}`,
			relayUrl: "wss://relay.example.test/relay",
		},
		onError ? { pool, onError } : { pool },
		{
			open(url) {
				const socket = new FakeWebSocket(url);
				socket.readyState = WebSocket.CONNECTING;
				sockets.push(socket);
				return socket;
			},
			accept: () => Promise.resolve({ serve }),
		},
	);
	return { host, handle, sockets };
}

Deno.test("rendezvous registration admits clear and Noise profiles", async () => {
	for (const transport of [TRANSPORT_CLEAR_KEYED_RELAY, TRANSPORT_NOISE_RELAY] as const) {
		const { host, handle, sockets } = registration({ transport });
		assert(handle.locator.transport === transport, "registration changed its profile");
		assert(host.advertised?.transport === transport, "Host advertised another profile");
		assert(
			handle.locator.designator === (transport === TRANSPORT_NOISE_RELAY ? SEALED_DESIGNATOR : DESIGNATOR),
			"registration advertised another name than its profile proves",
		);
		assert(sockets[0].url.endsWith(`?id=${DESIGNATOR}`), "registration is not under the Host's 64-digit key");
		await handle.stop();
	}
});

Deno.test("rendezvous stop retires registrations but preserves admitted sessions", async () => {
	const serving = Promise.withResolvers<void>();
	const admitted = Promise.withResolvers<void>();
	const { handle, sockets } = registration({
		serve: () => {
			admitted.resolve();
			return serving.promise;
		},
	});
	const ready = handle.ready();
	sockets[0].open();
	await ready;
	await admitted.promise;
	assert(sockets.length === 2, "accepted registration did not replenish the pool");
	const firstStop = handle.stop();
	assert(firstStop === handle.stop(), "rendezvous stop did not preserve one barrier");
	await firstStop;
	assert(sockets[0].closeCalls === 0, "listener stop closed a Host-owned accepted session");
	assert(sockets[1].closeCalls === 1, "listener stop did not close its pending registration");
	const draining = handle.drain();
	assert(draining === handle.drain(), "rendezvous drain did not preserve one barrier");
	let drained = false;
	void draining.then(() => drained = true);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(!drained, "rendezvous drain returned before an accepted session ended");
	serving.resolve();
	await draining;
	assert(drained, "rendezvous drain did not settle with its accepted session");
});

Deno.test("rendezvous stop joins each registration's physical close", async () => {
	const { handle, sockets: [socket] } = registration();
	socket.autoClose = false;
	const stopped = handle.stop();
	let settled = false;
	void stopped.then(() => settled = true);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(!settled, "rendezvous stop returned before its registration physically closed");
	socket.finishClose();
	await stopped;
	assert(settled, "rendezvous stop did not settle after physical close");
});

Deno.test("rendezvous readiness settles once and stop refuses pending waiters", async () => {
	const { handle: first, sockets } = registration();
	const firstReady = first.ready();
	sockets[0].open();
	await firstReady;
	await first.ready();
	await first.stop();

	const { handle: second } = registration();
	const secondReady = second.ready();
	await second.stop();
	await assertRejects(() => secondReady, "stopped before");
});

Deno.test("rendezvous reports registration and observer failures to the Host waist", async () => {
	const observerFailure = new Error("observer refused");
	const { host, handle, sockets } = registration({
		onError: () => {
			throw observerFailure;
		},
	});
	sockets[0].dispatchEvent(new Event("error"));
	await new Promise((resolve) => setTimeout(resolve, 0));
	assert(host.bindingFailures.length === 1, "registration failure missed the Host diagnostic waist");
	assert(
		host.bindingFailures[0].operation === "rendezvous.register.accept",
		"registration diagnostic lost its operation",
	);
	assert(host.observerFailures.length === 1, "throwing error observer escaped without a diagnostic");
	assert(host.observerFailures[0].error === observerFailure, "observer diagnostic lost exact identity");
	await handle.stop();
});

function refuseClose(socket: FakeWebSocket, refusal: unknown) {
	socket.close = () => {
		queueMicrotask(() => socket.finishClose());
		throw refusal;
	};
}

Deno.test("rendezvous stop preserves its first close refusal and later consequences", async () => {
	const { handle, sockets } = registration({ pool: 2 });
	const failures = [new Error("first close refused"), new Error("second close refused")];
	sockets.forEach((socket, index) => refuseClose(socket, failures[index]));
	const refusal = await assertRejects(() => handle.stop());
	assert(refusal === failures[0], "stop replaced its exact first close refusal");
	assert(secondaryFailures(refusal)[0] === failures[1], "stop dropped its later close refusal");
});

Deno.test("rendezvous stop reports a falsy close refusal exactly", async () => {
	for (const refusal of [null, undefined, false, 0, -0, NaN, ""]) {
		const { handle, sockets } = registration();
		refuseClose(sockets[0], refusal);
		const reason = await assertRejects(() => handle.stop());
		assert(Object.is(reason, refusal), `stop dropped the close refusal ${String(refusal)}`);
	}
});

Deno.test("rendezvous refuses an invalid pool before advertising or opening I/O", () => {
	for (const pool of [0, -1, Number.NaN]) {
		const host = new FakeHost();
		const sockets: FakeWebSocket[] = [];
		rejects(() => registration({ host, sockets, pool }), "positive safe integer");
		assert(host.advertised === null, "invalid registration changed Host reachability");
		assert(sockets.length === 0, "invalid registration opened a WebSocket");
	}
});
