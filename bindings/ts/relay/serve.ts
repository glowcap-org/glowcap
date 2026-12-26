// The runnable Deno reference relay for the ADR-0033 contract. It is the first-party
// consumer of this package's `webSocketRelay` and the Deno row of the
// cross-runtime relay matrix beside `bindings/python/relay.py` and
// `bindings/rust/relay`. It carries the raw bytes of a keyed CapTP session
// between a browser peer's WebSocket and an FFI host without parsing them, so
// the keyed handshake and session authority run end to end and the relay holds
// no capability.
//
// Three legs, dispatched by what the WebSocket names:
//   - `?to=host:port`         a raw TCP socket (kernel-backpressured).
//   - `?locator=<ocapn-uri>`  an iroh byte channel dialed through @glowcap/iroh's
//                             `dialLocatorForRelay`.
//   - `?rendezvous=<id>`      a bridge onto the inbound socket a non-listening
//                             peer registered under its key designator at
//                             `/register?id=<id>` (the ADR-0034 cold-dial leg).
//
// From a repository checkout, set GLOWCAP_LIB_DIR to an extracted C SDK's
// lib directory for iroh, or build the transport libraries as a contributor.
// It prints `RELAY_READY_MARKER <port>` on stdout once listening:
//     deno run --allow-all bindings/ts/relay/serve.ts <listen-port>
// Iroh targets need direct-addresses reachable from this localhost relay.
//
// The embedding app adds the target allow-list and capacity admission (see the
// rooms relay in apps/rooms/rust/services/src/web/relay.rs); this reference relays wherever
// it is pointed so the conformance proofs can drive it.

import {
	denoIrohChannel,
	denoTcpChannel,
	RELAY_READY_MARKER,
	type RelayConfig,
	relayFailureLogger,
	Rendezvous,
	webSocketRelay,
} from "./mod.ts";
import {
	BINDING_RELAY_IDLE_TIMEOUT_MAX_MS,
	BINDING_RELAY_IDLE_TIMEOUT_MS,
	BINDING_RELAY_MAX_BYTES_PER_SESSION,
} from "@glowcap/abi";
import { isKeyDesignator } from "@glowcap/runtime/transport";
import { checkRelayConfig } from "./relay.ts";

// Liveness is the idle timeout; the per-session byte total is a runaway backstop
// over the session's life, not a memory bound (instantaneous memory is bounded
// by the backpressure on both legs). Defaults come from generated binding policy.
// The conformance idle-timeout proof sets `GLOWCAP_RELAY_IDLE_MS` low; a
// production run leaves it unset and gets the 60s default. A value that is not
// a whole number of milliseconds in range stops the relay before it listens.
function idleTimeoutMsFromEnv(): number {
	let override: string | undefined;
	try {
		override = Deno.env.get("GLOWCAP_RELAY_IDLE_MS");
	} catch {
		// tolerant: without --allow-env the variable cannot be read, so the relay keeps the default.
		return BINDING_RELAY_IDLE_TIMEOUT_MS;
	}
	if (override == null || override === "") return BINDING_RELAY_IDLE_TIMEOUT_MS;
	const ms = /^[0-9]+$/.test(override) ? Number(override) : 0;
	if (ms < 1 || ms > BINDING_RELAY_IDLE_TIMEOUT_MAX_MS) {
		throw new Error(
			`GLOWCAP_RELAY_IDLE_MS="${override}" is not accepted: use a whole number of milliseconds ` +
				`from 1 through ${BINDING_RELAY_IDLE_TIMEOUT_MAX_MS}`,
		);
	}
	return ms;
}
// Run as a program, a refusal is one line on stderr and exit 1, as in the other
// relays. An importing module still gets the thrown error.
function relayIdleTimeoutMs(): number {
	try {
		return idleTimeoutMsFromEnv();
	} catch (error) {
		if (!import.meta.main || !(error instanceof Error)) throw error;
		console.error(`relay: ${error.message}`);
		Deno.exit(1);
	}
}
const relayConfig: RelayConfig = {
	idleTimeoutMs: relayIdleTimeoutMs(),
	maxBytesPerSession: BINDING_RELAY_MAX_BYTES_PER_SESSION,
};
// One check where the server is given its config, before it accepts a socket.
checkRelayConfig(relayConfig);

// The cold-dial rendezvous table (ADR-0034): identity → held inbound sockets.
// Admission counts held sockets, not identities: both the relay-wide descriptor
// budget and one identity's queue are bounded.
const rendezvous = new Rendezvous();
const max_registrations = 64;
const max_registrations_per_identity = 4;
const shutdown = new AbortController();
const relayShutdown = new AbortController();
const activeRelayWork = new Set<Promise<void>>();
const logRelayFailure = relayFailureLogger();
let relayShuttingDown = false;
let relayStop: Promise<void> | null = null;
const plaintextCanaryText = Deno.env.get("GLOWCAP_RELAY_PLAINTEXT_CANARY");
if (plaintextCanaryText?.length === 0) {
	throw new Error("GLOWCAP_RELAY_PLAINTEXT_CANARY must not be empty");
}
const plaintextCanary = plaintextCanaryText == null ? null : new TextEncoder().encode(plaintextCanaryText);
const canaryPrefix = plaintextCanary == null ? null : (() => {
	const prefix = new Uint32Array(plaintextCanary.length);
	for (let i = 1, matched = 0; i < plaintextCanary.length; i++) {
		while (matched > 0 && plaintextCanary[i] !== plaintextCanary[matched]) matched = prefix[matched - 1];
		if (plaintextCanary[i] === plaintextCanary[matched]) matched++;
		prefix[i] = matched;
	}
	return prefix;
})();
let auditedBinaryMessages = 0;
let plaintextCanaryMatches = 0;

/** Test-process evidence only: when the browser gate supplies a canary, scan
 * exactly the binary messages arriving at the relay without retaining them.
 * The default relay installs no listener and pays no per-message branch. */
function auditRelaySocket(socket: WebSocket): void {
	if (plaintextCanary == null || canaryPrefix == null) return;
	let matched = 0;
	socket.addEventListener("message", (event) => {
		if (!(event.data instanceof ArrayBuffer)) return;
		auditedBinaryMessages++;
		for (const byte of new Uint8Array(event.data)) {
			while (matched > 0 && byte !== plaintextCanary[matched]) matched = canaryPrefix[matched - 1];
			if (byte !== plaintextCanary[matched]) continue;
			matched++;
			if (matched !== plaintextCanary.length) continue;
			plaintextCanaryMatches++;
			matched = canaryPrefix[matched - 1];
		}
	});
}

function runRelay(
	socket: WebSocket,
	getChannel: Parameters<typeof webSocketRelay>[1],
	dialFailReason: string,
): void {
	if (relayShuttingDown) {
		socket.close(1001, "relay shutting down");
		return;
	}
	const work = webSocketRelay(socket, getChannel, dialFailReason, relayConfig, {
		signal: relayShutdown.signal,
	}).catch((err) => {
		// Process shutdown closes every admitted socket below. That deliberately
		// interrupts the pump's pending read and has the signal handler as its
		// recipient; it is not an unexpected serving failure.
		if (relayShuttingDown) return;
		logRelayFailure(err);
	});
	activeRelayWork.add(work);
	void work.finally(() => activeRelayWork.delete(work));
}

/** Dispatch one upgraded WebSocket to the channel its query names, then hand it
 * to the shared byte pump. One of `?to=host:port`, `?locator=<uri>`, or
 * `?rendezvous=<id>` must be present; the dials are @glowcap/relay's shared,
 * hardened channel factories, and a rendezvous is a bridge onto a held
 * registered socket. */
function relay(socket: WebSocket, query: URLSearchParams): void {
	const to = query.get("to");
	const locator = query.get("locator");
	const rendezvous_id = query.get("rendezvous");
	if (rendezvous_id != null) {
		if (!isKeyDesignator(rendezvous_id)) {
			socket.close(1008, "invalid rendezvous designator");
			return;
		}
		// The dial takes the held socket: `take` removes the registration, so
		// nothing takes it before the relay is ready to own it. `webSocketRelay`
		// calls the dial in this same turn once its checks pass.
		runRelay(
			socket,
			() => {
				const held = rendezvous.take(rendezvous_id);
				if (held === undefined) throw new Error("no socket is held for this designator");
				return Promise.resolve(held);
			},
			"rendezvous: peer not registered",
		);
		return;
	}
	if (locator != null) {
		runRelay(
			socket,
			() => denoIrohChannel(locator, "direct"),
			"iroh relay dial failed",
		);
		return;
	}
	if (to != null) {
		const colon = to.lastIndexOf(":");
		const port = colon === -1 ? NaN : Number(to.slice(colon + 1));
		if (Number.isInteger(port) && port >= 1 && port <= 65535) {
			const host = to.slice(0, colon);
			runRelay(
				socket,
				() => denoTcpChannel(host, port),
				"TCP relay target unreachable",
			);
			return;
		}
	}
	socket.close(1008, "relay requires ?to=host:port or ?locator=<uri>");
}

const listenPort = Number(Deno.args[0] ?? "0");
const tlsCertPath = Deno.env.get("GLOWCAP_RELAY_TLS_CERT");
const tlsKeyPath = Deno.env.get("GLOWCAP_RELAY_TLS_KEY");
let tls: { readonly cert: string; readonly key: string } | null = null;
if (tlsCertPath != null && tlsKeyPath != null) {
	tls = { cert: await Deno.readTextFile(tlsCertPath), key: await Deno.readTextFile(tlsKeyPath) };
} else if (tlsCertPath != null || tlsKeyPath != null) {
	throw new Error("GLOWCAP_RELAY_TLS_CERT and GLOWCAP_RELAY_TLS_KEY must be set together");
}

const serveOptions: Deno.ServeTcpOptions = {
	hostname: "127.0.0.1",
	port: listenPort,
	signal: shutdown.signal,
	onListen: ({ port }) => console.log(`${RELAY_READY_MARKER} ${port}`),
};
const handler = (req: Request): Response => {
	const url = new URL(req.url);
	// RFC 6455 makes the Upgrade token case-insensitive, and clients disagree
	// on the casing (net/rfc6455 sends "WebSocket").
	if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") {
		return new Response("relay only", { status: 404 });
	}
	if (url.pathname === "/register") {
		const id = url.searchParams.get("id");
		if (id == null) return new Response("register requires ?id=<designator>", { status: 400 });
		if (!isKeyDesignator(id)) {
			return new Response("invalid rendezvous designator", { status: 400 });
		}
		if (
			rendezvous.heldCount() >= max_registrations ||
			rendezvous.heldFor(id) >= max_registrations_per_identity
		) {
			return new Response("rendezvous capacity exceeded", { status: 503 });
		}
		// The relay's result-bearing byte pump owns the explicit idle timeout and
		// pair-atomic teardown. Disable Deno's independent WebSocket ping timer so
		// it cannot preempt that owner with an uncorrelated transport close.
		const { socket, response } = Deno.upgradeWebSocket(req, { idleTimeout: 0 });
		auditRelaySocket(socket);
		// Register at once, not at onopen: the wrap buffers the accept side's
		// early hello from the instant the socket exists (ADR-0034).
		if (!rendezvous.register(id, socket)) {
			socket.close(1001, "relay shutting down");
		}
		return response;
	}
	if (url.pathname !== "/relay") {
		return new Response("relay only", { status: 404 });
	}
	const { socket, response } = Deno.upgradeWebSocket(req, { idleTimeout: 0 });
	auditRelaySocket(socket);
	socket.onopen = () => relay(socket, url.searchParams);
	return response;
};
if (tls == null) Deno.serve(serveOptions, handler);
else Deno.serve({ ...serveOptions, ...tls }, handler);

function stop(): Promise<void> {
	if (relayStop != null) return relayStop;
	relayShuttingDown = true;
	relayStop = (async () => {
		const registrations = rendezvous.close();
		relayShutdown.abort();
		await Promise.allSettled([registrations, ...activeRelayWork]);
		if (plaintextCanary != null) {
			console.log(`DENO-RELAY-AUDIT ${auditedBinaryMessages} ${plaintextCanaryMatches}`);
		}
		shutdown.abort();
	})();
	return relayStop;
}

Deno.addSignalListener("SIGINT", () => void stop());
Deno.addSignalListener("SIGTERM", () => void stop());
