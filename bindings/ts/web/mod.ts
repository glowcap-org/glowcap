// @glowcap/web: the browser entry for the glowcap runtime (ADR-0034).
//
// A browser tab becomes a real OCapN peer: the same sans-io protocol core the
// FFI archives link, compiled to wasm32 (`zig build wasm-host` →
// `glowcap_host.wasm`), with the byte channel on a WebSocket. The proof
// (`zig build web-peer-test`) covers the keyed handshake, fetch and call, and
// a host call back into a wasm-hosted object. `init` instantiates the module,
// builds the runtime adapter over it (FFI over linear memory,
// struct layout from the module's own descriptor), installs the
// adapter, and only then loads `@glowcap/runtime`, so the same `Session` /
// `Server` / `connect` surface every dlopen runtime uses runs unchanged on
// top of it.
//
//   import { init } from "@glowcap/web";
//   const runtime = await init({ wasm: await fetch("/glowcap_host.wasm") });
//   const session = await runtime.connect(locator);
//
// The one seam a page may need to shape is `wsUrl`: how a dial's host:port
// maps onto the WebSocket URL that carries its bytes (dial the peer directly
// by default, or point every dial at a byte gateway).

import { makeWebAdapter } from "./adapter.ts";
import { relayedIrohBudgetMs } from "./relay_budget.ts";
import { INVALID_ARGUMENT, TRANSPORT_ONION } from "@glowcap/abi";
import type { Connector, ConnectorRequest, Host, HostOptions, Locator, Runtime } from "@glowcap/runtime";

/** What `init` accepts as the wasm module source. */
export type WasmSource =
	| WebAssembly.Module
	| BufferSource
	| Response
	| Promise<Response>;

/** Options for the browser's managed default Runtime. They choose its wire profile, identity seed, extra byte
 * connectors, and handshake budget. */
export interface WebRuntimeOptions extends Pick<HostOptions, "profile" | "codec" | "captpVersion" | "features"> {
	/** Durable identity seed for this managed Runtime. */
	seed?: Uint8Array;
	/** Additional browser-owned byte connectors. */
	connectors?: readonly Connector[];
	/** Omit for the default handshake timeout. Pass `null` or `0` to wait without a limit. */
	handshakeTimeoutMs?: number | null;
}

/** Options for `init`. `wasm` supplies the core module, and the inherited runtime options configure the managed
 * Runtime. */
export interface WebInitOptions extends WebRuntimeOptions {
	/** The `glowcap_host.wasm` module: compiled module, raw bytes, or a
	 * `fetch` response (streamed when the host supports it). */
	wasm: WasmSource;
	/** Map a dial's host:port to its WebSocket URL; defaults to
	 * `ws://host:port/` (the peer itself accepts WebSocket). */
	wsUrl?: WsUrl;
	/** Map an `ocapn://` locator (an FFI-only transport such as iroh) to the
	 * WebSocket URL of a byte relay that dials it, e.g.
	 * `` (loc) => `wss://example/relay?locator=${encodeURIComponent(loc)}` ``.
	 * Without it, dialing an FFI-only locator refuses. Cold-dialing a
	 * `clear-keyed-relay` peer is not configured here: its locator carries the relay
	 * route in its `rendezvous-relay` hint, which the `@glowcap/relay`
	 * connector follows (ADR-0034). */
	relayUrl?: (locator: string) => string;
}

type RuntimeModule = typeof import("@glowcap/runtime");
type TransportModule = typeof import("@glowcap/runtime/transport");

/** The runtime vocabulary plus the browser's managed default Runtime. */
export type WebRuntime = RuntimeModule & {
	readonly runtime: Runtime;
	readonly host: Runtime["host"];
	connect: Runtime["connect"];
	close(): Promise<void>;
	openRuntime(options?: WebRuntimeOptions): Promise<Runtime>;
};

// The same registry key `internal/ffi/runtime.ts` consults before probing for
// a runtime; `Symbol.for` pairs the two without importing the runtime early
// (importing it would run its adapter selection before ours is installed).
const injected_adapter_key = Symbol.for("glowcap.runtime.adapter");

/** Map a peer address to a direct WebSocket or a byte gateway. */
export type WsUrl = (host: string, port: number) => string;
export { IROH_RELAY_DIAL_ALLOWANCE_MS } from "./relay_budget.ts";
// The WebSocket byte channel and the rendezvous accept half are runtime-neutral
// runtime surface (ADR-0034); re-exported here so a page keeps one import. The
// redeeming (dialing) side follows the locator's `rendezvous-relay` hint
// through the `@glowcap/relay` connector, so one mechanism carries every cold
// dial.
export { openWebSocketChannel, type RendezvousHandle, serveRendezvous, webSocketChannel } from "@glowcap/runtime";

let loaded: Promise<WebRuntime> | null = null;
let loadedOptions: WebInitOptions | null = null;

/** The configured relay mapping for FFI-only locators, read by the browser
 * dial path for FFI-only transports (`browser_iroh_stub.ts`). Null before `init` or
 * when the page configured none. */
export function _relayUrl(): ((locator: string) => string) | null {
	return loadedOptions?.relayUrl ?? null;
}

/** Instantiate the wasm peer and load the glowcap runtime over it. One
 * configuration per page: the runtime binds its adapter at load, so a repeat
 * call with the same options object returns the first load, a repeat with a
 * different one throws, and an invalid Wasm source may be corrected and
 * retried before the runtime binds its adapter. */
export function init(options: WebInitOptions): Promise<WebRuntime> {
	if (loaded !== null) {
		if (loadedOptions !== options) {
			throw new Error(
				"glowcap web: init was already called with a different configuration",
			);
		}
		return loaded;
	}
	loadedOptions = options;
	loaded = initFresh(options);
	loaded.catch(() => {
		loaded = null;
		loadedOptions = null;
	});
	return loaded;
}

async function initFresh(options: WebInitOptions): Promise<WebRuntime> {
	// The module imports the two hosted-object callback shapes: behavior dispatch
	// and FFI actor retirement. The adapter fills these late-bound slots when
	// the runtime registers its shared trampolines.
	let behaviorTrampoline:
		| ((...args: number[]) => number)
		| null = null;
	let hostedFreeTrampoline: ((ctx: number) => void) | null = null;
	const imports: WebAssembly.Imports = {
		env: {
			glowcap_behavior_trampoline: (...args: number[]): number =>
				behaviorTrampoline === null ? INVALID_ARGUMENT : behaviorTrampoline(...args),
			glowcap_hosted_free_trampoline: (ctx: number): void => hostedFreeTrampoline?.(ctx),
		},
	};

	const instance = await instantiate(options.wasm, imports);
	const web = makeWebAdapter(instance.exports);
	// Route the module's trampoline import through the adapter: it converts
	// the raw i32s to the runtime's bigint vocabulary and forwards to whatever
	// callback the runtime registered through `makeCallback`.
	behaviorTrampoline = (ctx, turn, verbPtr, verbLen, argsPtr, argsLen, outReply) =>
		web.behaviorTrampolineImport(ctx, turn, verbPtr, verbLen, argsPtr, argsLen, outReply);
	hostedFreeTrampoline = (ctx) => web.hostedFreeTrampolineImport(ctx);

	// Claim the slot after the last await. Another bundle may have finished first.
	if (Reflect.get(globalThis, injected_adapter_key) !== undefined) {
		throw new Error("glowcap web: a runtime adapter is already installed");
	}
	Reflect.set(globalThis, injected_adapter_key, web.adapter);
	try {
		const runtimeApi = await import("@glowcap/runtime");
		if (await runtimeApi.ensureRuntimeReady() !== web.adapter) {
			throw new Error("glowcap web: the runtime already bound another adapter. Reload the page before retrying.");
		}
		const { dialWebSocketSession } = await import("@glowcap/runtime/transport");
		// Only forward identity and protocol choices. Extra properties on a
		// JS object must never select a provider or transfer an existing Host.
		const openRuntime = async (
			{ profile, codec, captpVersion, features, seed, handshakeTimeoutMs, connectors }: WebRuntimeOptions = {},
		): Promise<Runtime> =>
			await runtimeApi.Runtime.open({
				profile,
				codec,
				captpVersion,
				features,
				seed,
				handshakeTimeoutMs,
				connectors: [
					...browserConnectors(runtimeApi, dialWebSocketSession, options),
					...(connectors ?? []),
				],
			});
		const runtime = await openRuntime(options);
		return Object.assign({}, runtimeApi, {
			runtime,
			host: runtime.host,
			connect: runtime.connect.bind(runtime),
			close: runtime.close.bind(runtime),
			openRuntime,
		});
	} catch (error) {
		// Withdraw this attempt's registration. Any adapter the runtime has
		// committed remains selected for its live symbols.
		if (Reflect.get(globalThis, injected_adapter_key) === web.adapter) {
			Reflect.deleteProperty(globalThis, injected_adapter_key);
		}
		throw error;
	}
}

function browserConnectors(
	runtimeApi: RuntimeModule,
	dialWebSocketSession: TransportModule["dialWebSocketSession"],
	options: WebInitOptions,
): Connector[] {
	const wsUrl = options.wsUrl ?? ((host: string, port: number) => `ws://${host}:${port}/`);
	const tcp = new runtimeApi.Connector(
		[runtimeApi.TRANSPORT_TCP, runtimeApi.TRANSPORT_CLEAR_KEYED_TCP],
		async (host, locator, request) => {
			const address = locator.transport === runtimeApi.TRANSPORT_TCP
				? locator.designator
				: runtimeApi.stringHint(locator, runtimeApi.HINT_DIRECT_ADDRESSES);
			if (address == null) {
				throw new runtimeApi.GlowcapError(
					INVALID_ARGUMENT,
					`${locator.transport} requires a direct-addresses hint`,
				);
			}
			const { hostname, port } = runtimeApi.designatorHostPort(address);
			return await dialWebSocketSession(host, locator, request, wsUrl(hostname, port), null);
		},
	);
	const connectors = [tcp];
	const { relayUrl } = options;
	if (relayUrl != null) {
		const viaRelay = (
			verifiedChannelKey: (locator: Locator) => string | null,
			budgetMs: (checkedMs: number | null) => number | null = (checkedMs) => checkedMs,
		) =>
		async (host: Host, locator: Locator, request: ConnectorRequest) =>
			await dialWebSocketSession(
				host,
				locator,
				request,
				relayUrl(runtimeApi.formatLocatorUri(locator)),
				verifiedChannelKey(locator),
				budgetMs(request.handshakeTimeoutMs),
			);
		connectors.push(
			// The relay dials iroh itself and its QUIC handshake proves the node
			// id, so the designator is the channel's verified key.
			new runtimeApi.Connector(
				[runtimeApi.TRANSPORT_IROH],
				viaRelay(
					(locator) => locator.designator,
					// The relay may spend the runtime's dial retry budget before
					// forwarding the first handshake byte to this browser.
					relayedIrohBudgetMs,
				),
			),
			// An onion service id is an address, not an identity (ADR-0042), so
			// the relayed channel proves no key and the session reports what the
			// partner claims about itself.
			new runtimeApi.Connector([TRANSPORT_ONION], viaRelay(() => null)),
		);
	}
	return connectors;
}

async function instantiate(
	source: WasmSource,
	imports: WebAssembly.Imports,
): Promise<WebAssembly.Instance> {
	const resolved = await source;
	if (resolved instanceof WebAssembly.Module) {
		return new WebAssembly.Instance(resolved, imports);
	}
	if (isResponse(resolved)) {
		if (!resolved.ok) {
			throw new Error(
				`glowcap web: Wasm request failed${resolved.url ? ` for ${resolved.url}` : ""}: ` +
					`HTTP ${resolved.status}${resolved.statusText ? ` ${resolved.statusText}` : ""}`,
			);
		}
		const mime = resolved.headers.get("content-type")?.split(";", 1)[0].trim().toLowerCase();
		if (mime === "application/wasm" && typeof WebAssembly.instantiateStreaming === "function") {
			return (await WebAssembly.instantiateStreaming(resolved, imports)).instance;
		}
		const bytes = await resolved.arrayBuffer();
		return (await WebAssembly.instantiate(bytes, imports)).instance;
	}
	// An ArrayBuffer from another window has a different prototype. Let
	// WebAssembly check the source's internal slots.
	return (await WebAssembly.instantiate(resolved, imports)).instance;
}

function isResponse(value: BufferSource | Response): value is Response {
	return typeof Response !== "undefined" && value instanceof Response;
}
