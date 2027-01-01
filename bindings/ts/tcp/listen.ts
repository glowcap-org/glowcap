// Generic driver listener surfaces. The driver owns the socket,
// admission, handshake, events, and terminal release; this module only
// projects listener metadata and accepted handles into the TypeScript API.

import {
	designatorHostPort,
	DriverListener,
	DriverServer,
	formatPeerUri,
	GlowcapError,
	HINT_DIRECT_ADDRESSES,
	Host,
	openDriverServer,
	stringHint,
	TRANSPORT_CLEAR_KEYED_TCP,
	TRANSPORT_NOISE_TCP,
	TRANSPORT_TCP,
} from "@glowcap/runtime/transport";
import type { Codec } from "@glowcap/runtime/transport";
import { addressDesignator } from "./address.ts";
import {
	installProvider as installTcpProvider,
	type Profile,
	type ProfileValue,
	type StreamOptions,
} from "./transport.ts";
import { INVALID_ARGUMENT, TCP_PROFILE_CLEAR_KEYED_TCP, TCP_PROFILE_NOISE_TCP, TCP_PROFILE_TCP } from "@glowcap/abi";

/** Configure a TCP listener and the Host shared by its accepted sessions. */
export interface ListenOptions {
	/** Socket options inherited by every TCP stream this listener admits. */
	readonly stream?: StreamOptions;
	/** Dialable address to sign when the socket binds a wildcard interface. */
	readonly advertisedHost?: string;
	/** Cancel listener construction before the driver reports readiness. */
	readonly signal?: AbortSignal;
	/** Reuse this Host's identity, publications, and handoff router. */
	readonly host?: Host;
	/** Wire codec for a newly minted Host. */
	readonly codec?: Codec;
}

/** A keyed listener creates an identity from `seed` or shares `host`.
 * Supplying neither creates a fresh identity. */
export type KeyedListenOptions =
	| (Omit<ListenOptions, "host"> & {
		/** Reuse this 32-byte identity seed across restarts. */
		readonly seed?: Uint8Array;
		readonly host?: never;
	})
	| (Omit<ListenOptions, "host"> & {
		/** Share an existing Host instead of supplying a separate seed. */
		readonly host: Host;
		readonly seed?: never;
	});

/** A driver listener. Its Host is the driver's Host wrapper, which is
 * either minted by the loop or the exact supplied wrapper transferred through
 * `glowcap_driver_take_host`. */
export class Server extends DriverServer {
	get port(): number {
		const locator = this.locator;
		const address = stringHint(locator, HINT_DIRECT_ADDRESSES) ?? locator.designator;
		return designatorHostPort(address).port;
	}
}

function configureTcpProfileListener(
	listener: DriverListener,
	transport: string,
	options: ListenOptions,
): void {
	const locator = listener.locator();
	const boundDirect = stringHint(locator, HINT_DIRECT_ADDRESSES) ??
		(transport === TRANSPORT_TCP ? locator.designator : null);
	if (boundDirect == null) {
		throw new GlowcapError(
			INVALID_ARGUMENT,
			`${transport} listener locator has no ${HINT_DIRECT_ADDRESSES} hint`,
		);
	}
	const direct = dialableSocketAddress(boundDirect, options.advertisedHost);
	if (direct !== boundDirect) {
		listener.advertise(
			transport === TRANSPORT_TCP ? formatPeerUri(transport, direct) : formatPeerUri(
				transport,
				locator.designator,
				new Map([[HINT_DIRECT_ADDRESSES, direct]]),
			),
		);
	}
	listener.select();
}

function wildcardHost(hostname: string): boolean {
	const bare = hostname.startsWith("[") && hostname.endsWith("]") ? hostname.slice(1, -1) : hostname;
	const ipv6Unspecified = bare.includes(":") &&
		bare.split(":").every((part) => part === "" || /^0+$/.test(part));
	return bare === "0.0.0.0" || ipv6Unspecified;
}

function dialableSocketAddress(boundAddress: string, advertisedHost?: string): string {
	const { hostname, port } = designatorHostPort(boundAddress);
	if (wildcardHost(hostname) && advertisedHost == null) {
		throw new GlowcapError(
			INVALID_ARGUMENT,
			"a wildcard bind has no dialable address; provide advertisedHost",
		);
	}
	if (advertisedHost != null && wildcardHost(advertisedHost)) {
		throw new GlowcapError(INVALID_ARGUMENT, "an advertised host must be dialable");
	}
	return advertisedHost == null ? boundAddress : addressDesignator(advertisedHost, port);
}

/** Bind one TCP profile through the generic driver, with a provider that
 * registers only that profile. A supplied Host is transferred before binding,
 * preserving that wrapper as the server's Host authority. */
function listenProfile(
	transport: Profile,
	profile: ProfileValue,
	bindHost: string,
	port: number,
	options: ListenOptions,
	seed?: Uint8Array,
): Promise<Server> {
	return openDriverServer({
		host: options.host,
		seed,
		codec: options.codec,
		async open(loop, adopt, ownedLoop) {
			installTcpProvider(loop, { stream: options.stream, profiles: [profile] });
			const listener = adopt(
				await DriverListener.open(loop, transport, addressDesignator(bindHost, port), options.signal),
			);
			configureTcpProfileListener(listener, transport, options);
			return new Server({ listener, ownedLoop });
		},
	});
}

export function listen(
	bindHost: string,
	port: number,
	options: ListenOptions = {},
): Promise<Server> {
	return listenProfile(TRANSPORT_TCP, { profile: TCP_PROFILE_TCP }, bindHost, port, options);
}

/** Bind a driver-loop `noise-tcp` server. Reuse the optional 32-byte `seed`
 * across restarts to keep the same durable key designator; a fresh per-process
 * session-key root is still drawn. */
export function listenNoise(
	bindHost: string,
	port: number,
	options: KeyedListenOptions = {},
): Promise<Server> {
	return listenProfile(
		TRANSPORT_NOISE_TCP,
		{ profile: TCP_PROFILE_NOISE_TCP },
		bindHost,
		port,
		options,
		options.seed,
	);
}

export function listenClearKeyed(
	bindHost: string,
	port: number,
	options: KeyedListenOptions = {},
): Promise<Server> {
	return listenProfile(
		TRANSPORT_CLEAR_KEYED_TCP,
		{ profile: TCP_PROFILE_CLEAR_KEYED_TCP },
		bindHost,
		port,
		options,
		options.seed,
	);
}
