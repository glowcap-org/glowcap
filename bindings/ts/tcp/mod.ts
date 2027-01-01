// The TCP provider package owns locator construction and FFI listening for
// all three profiles it advertises. A provider registers `noise` alone unless
// its `Config.profiles` lists more. Importing the package remains safe before
// a browser installs its wasm runtime adapter: FFI code loads only when a
// listener or `@glowcap/tcp/transport` operation is used.

import {
	TCP_PROFILE_CLEAR_KEYED_TCP,
	TCP_PROFILE_NOISE_TCP,
	TCP_PROFILE_TCP,
	TRANSPORT_CLEAR_KEYED_TCP,
	TRANSPORT_NOISE_TCP,
	TRANSPORT_TCP,
} from "@glowcap/abi";
import { clearKeyedLocator, locator as plainLocator, noiseLocator } from "./address.ts";
import type { KeyedListenOptions, ListenOptions, Server } from "./listen.ts";

export { addressDesignator, locator } from "./address.ts";
export type { KeyedListenOptions, ListenOptions, Server } from "./listen.ts";
export type { Config, Keepalive, OperationOptions, Profile, ProfileValue, StreamOptions } from "./transport.ts";
export { options, provider } from "./transport.ts";

/** Bind the plain profile through this package's FFI provider. */
export async function listen(
	hostname: string,
	port: number,
	options: ListenOptions = {},
): Promise<Server> {
	return await (await import("./listen.ts")).listen(hostname, port, options);
}

async function listenClearKeyed(
	hostname: string,
	port: number,
	options: KeyedListenOptions = {},
): Promise<Server> {
	return await (await import("./listen.ts")).listenClearKeyed(hostname, port, options);
}

async function listenNoise(
	hostname: string,
	port: number,
	options: KeyedListenOptions = {},
): Promise<Server> {
	return await (await import("./listen.ts")).listenNoise(hostname, port, options);
}

/** The plain cleartext profile over this TCP package. List it in `Config.profiles` to register it. */
export const plain = {
	profile: TCP_PROFILE_TCP,
	locator: plainLocator,
	listen,
};

/** The identity-addressed cleartext profile over this TCP package. */
export const clearKeyed = {
	profile: TCP_PROFILE_CLEAR_KEYED_TCP,
	locator: clearKeyedLocator,
	listen: listenClearKeyed,
};

/** The Noise_XK-sealed profile over this TCP package. */
export const noise = {
	profile: TCP_PROFILE_NOISE_TCP,
	locator: noiseLocator,
	listen: listenNoise,
};

/** This package's three profiles, in its own words (`ProfileInfo`). */
export const profiles = [
	{
		transport: TRANSPORT_TCP,
		summary: "Plain TCP, in the clear. For local development and peers that speak nothing else.",
		reference: "",
		referenceName: "",
		takes: [
			{ name: "bind", kind: "host", hint: "127.0.0.1" },
			{ name: "port", kind: "port", hint: "an ephemeral port" },
			{ name: "advertise", kind: "host", hint: "the bound address" },
		],
	},
	{
		transport: TRANSPORT_CLEAR_KEYED_TCP,
		summary: "TCP dialed by key designator. Still in the clear: the key names a dial target and proves nobody.",
		reference: "",
		referenceName: "",
		takes: [
			{ name: "bind", kind: "host", hint: "127.0.0.1" },
			{ name: "port", kind: "port", hint: "an ephemeral port" },
			{ name: "advertise", kind: "host", hint: "the bound address" },
		],
	},
	{
		transport: TRANSPORT_NOISE_TCP,
		summary: "TCP sealed end to end with Noise_XK. Finishing the handshake proves the peer's durable key.",
		reference: "https://noiseprotocol.org/",
		referenceName: "Noise",
		takes: [
			{ name: "bind", kind: "host", hint: "127.0.0.1" },
			{ name: "port", kind: "port", hint: "an ephemeral port" },
			{ name: "advertise", kind: "host", hint: "the bound address" },
		],
	},
] as const satisfies readonly import("@glowcap/runtime/transport").ProfileInfo[];
