/**
 * Provider configuration and raw framed TCP connections for Deno.
 * Use `Netlayer` to open listeners and connections when your program moves
 * frames itself. Release connections before their listener and netlayer.
 * Blocking operations run off the JavaScript thread and refuse synchronous FFI
 * runtimes. Most applications use `@glowcap/tcp` with `Runtime` instead.
 *
 * @module
 */

import {
	AsyncFfiWriteQueue,
	checkDiagnosedCall,
	checkedMaxFrameBytes,
	codecId,
	consumedReleaseFailure,
	FfiDiagnostic,
	FfiHandle,
	FfiParent,
	GlowcapError,
	MANAGED_FRAME_BYTES_OFF,
	MANAGED_FRAME_LEN_OFF,
	MANAGED_FRAME_SIZE,
	outPointer,
	readBytes,
	readErrorSlot,
	releaseManagedFrame,
	requireOffThreadFfi,
	SingleFlight,
	TCP_CONFIG_PROFILES_OFF,
	TCP_CONFIG_SIZE,
	TCP_CONFIG_STREAM_OFF,
	TCP_STREAM_OPTIONS_KEEPALIVE_COUNT_OFF,
	TCP_STREAM_OPTIONS_KEEPALIVE_IDLE_SEC_OFF,
	TCP_STREAM_OPTIONS_KEEPALIVE_INTERVAL_SEC_OFF,
	TCP_STREAM_OPTIONS_SIZE,
	TRANSPORT_PROVIDER_SIZE,
} from "@glowcap/runtime/transport";
import type { Codec, ProviderTarget, Ptr } from "@glowcap/runtime/transport";
import { tcpS } from "./ffi.ts";
import {
	RAW_TRANSPORT_DEFAULT_FRAME_CAP,
	releaseResultCode,
	TCP_PROFILE_NOISE_TCP,
	TRANSPORT_KEYED_TCP,
	TRANSPORT_NOISE_TCP,
	TRANSPORT_TCP,
} from "@glowcap/abi";

const OK = 0;

/** TCP keepalive settings. `idleSeconds` is the idle time before the first probe, `intervalSeconds` the gap between
 * probes, and `count` the unanswered probes that end the connection. All three zero turns keepalive off, and a mix of
 * zero and nonzero values is refused. */
export interface Keepalive {
	readonly idleSeconds: number;
	readonly intervalSeconds: number;
	readonly count: number;
}

/** Socket-level options applied to every dialed or accepted TCP stream. */
export interface StreamOptions {
	readonly keepalive?: Keepalive;
}

/** A transport name the TCP archive serves. */
export type Profile = typeof TRANSPORT_TCP | typeof TRANSPORT_KEYED_TCP | typeof TRANSPORT_NOISE_TCP;

/** Provider-wide TCP configuration, inherited by every dialed or accepted stream. A dial's `OperationOptions` can
 * override it. `profiles` lists the profile values the provider registers (`plain`, `keyed`, `noise`) and defaults to
 * `[noise]`. Plain `tcp` and `keyed-tcp` are cleartext with no peer proof, so each is an explicit opt-in. The list
 * limits which TCP profiles this provider registers, and other providers still dial their own transports. The raw
 * `Netlayer.listen` and `Netlayer.connect` verbs speak plain `tcp` and are independent of the list. The C library
 * refuses an empty list with `INVALID_ARGUMENT` when the netlayer is created, which is when a provider is installed. */
export interface Config {
	readonly stream?: StreamOptions | undefined;
	readonly profiles?: readonly ProfileValue[];
}

/** A profile value of this package (`plain`, `keyed`, or `noise`): it carries the bit the provider registers. */
export interface ProfileValue {
	readonly profile: number;
}

/** Per-dial TCP policy overriding the provider's inherited Config. */
export interface OperationOptions {
	readonly stream?: StreamOptions;
}

function u32(value: number, name: string): number {
	if (!Number.isInteger(value) || value < 0 || value > 0xffff_ffff) {
		throw new RangeError(`${name} must fit an unsigned 32-bit integer`);
	}
	return value;
}

function encodeStreamOptions(options: StreamOptions = {}): Uint8Array {
	const raw = new Uint8Array(TCP_STREAM_OPTIONS_SIZE);
	const keepalive = options.keepalive;
	if (keepalive == null) return raw;
	const view = new DataView(raw.buffer);
	view.setUint32(
		TCP_STREAM_OPTIONS_KEEPALIVE_IDLE_SEC_OFF,
		u32(keepalive.idleSeconds, "keepalive.idleSeconds"),
		true,
	);
	view.setUint32(
		TCP_STREAM_OPTIONS_KEEPALIVE_INTERVAL_SEC_OFF,
		u32(keepalive.intervalSeconds, "keepalive.intervalSeconds"),
		true,
	);
	view.setUint32(
		TCP_STREAM_OPTIONS_KEEPALIVE_COUNT_OFF,
		u32(keepalive.count, "keepalive.count"),
		true,
	);
	return raw;
}

function encodeConfig(config: Config): Uint8Array {
	const raw = new Uint8Array(TCP_CONFIG_SIZE);
	raw.set(encodeStreamOptions(config.stream), TCP_CONFIG_STREAM_OFF);
	const set = (config.profiles ?? [{ profile: TCP_PROFILE_NOISE_TCP }]).reduce(
		(bits, value) => bits | value.profile,
		0,
	);
	new DataView(raw.buffer).setUint32(TCP_CONFIG_PROFILES_OFF, set, true);
	return raw;
}

/** Build a typed per-operation override for `Runtime.connect`. */
export function options(
	value: OperationOptions = {},
): import("@glowcap/runtime").TransportOperationOptions {
	return {
		transports: [TRANSPORT_TCP, TRANSPORT_KEYED_TCP, TRANSPORT_NOISE_TCP],
		data: encodeStreamOptions(value.stream),
	};
}

// The calling thread's last error from the TCP transport, or null when there is
// none. The transport keeps its own thread-local slot, so a tcp call's
// diagnostic is read here, never from the core's `glowcap_last_error`.
function tcpLastError(): string | null {
	return readErrorSlot(tcpS.glowcap_tcp_last_error);
}

// A failed TCP-transport call: read its diagnostic from the transport's own
// thread-local last-error and pass it explicitly, so `GlowcapError` never
// scrapes the unrelated core-family `glowcap_last_error`.
function checkTcp(code: number): void {
	if (code !== OK) {
		throw new GlowcapError(
			code,
			tcpLastError() ?? `tcp transport call failed (code ${code})`,
		);
	}
}

/** A TCP connection whose potentially blocking operations run off-thread. */
export class Connection {
	readonly #ffi: FfiHandle;
	readonly #parent: FfiParent<Connection | Listener>;
	readonly #reads = new SingleFlight("tcp read");
	readonly #writes: AsyncFfiWriteQueue;
	readonly #readDiagnostic = new FfiDiagnostic("tcp");
	readonly #writeDiagnostic = new FfiDiagnostic("tcp");
	constructor(raw: Ptr, parent: FfiParent<Connection | Listener>, maxFrameBytes: number) {
		this.#parent = parent;
		this.#writes = new AsyncFfiWriteQueue("tcp", maxFrameBytes);
		this.#ffi = new FfiHandle(
			"tcp connection",
			raw,
			(p) => checkTcp(tcpS.glowcap_tcp_conn_shutdown(p)),
			async (p) => {
				try {
					await checkDiagnosedCall(
						"tcp",
						"connection release",
						async (error, cap, errorLen) =>
							releaseResultCode(await tcpS.glowcap_tcp_conn_release(p, error, cap, errorLen)),
					);
				} catch (error) {
					consumedReleaseFailure(error);
				}
			},
			(retirement) => this.#parent.retire(this, retirement),
		);
		if (!parent.adopt(this)) throw new Error("tcp netlayer is released");
	}
	close(): void {
		this.#ffi.close();
	}
	[Symbol.dispose](): void {
		this.close();
	}
	/** Wait for one whole frame. Throws GLOWCAP_ERR_CLOSED on clean EOF. */
	readFrame(): Promise<Uint8Array> {
		requireOffThreadFfi("tcp", "readFrame");
		return this.#reads.run(() =>
			this.#ffi.use(async (raw) => {
				const mf = new Uint8Array(MANAGED_FRAME_SIZE);
				try {
					await this.#readDiagnostic.check("read frame", (error, cap, errorLen) =>
						tcpS.glowcap_tcp_conn_read_frame(
							raw,
							mf,
							error,
							cap,
							errorLen,
						));
					const dv = new DataView(mf.buffer);
					return readBytes(
						dv.getBigUint64(MANAGED_FRAME_BYTES_OFF, true),
						dv.getBigUint64(MANAGED_FRAME_LEN_OFF, true),
					);
				} finally {
					releaseManagedFrame(mf);
				}
			})
		);
	}
	writeFrame(frame: Uint8Array): Promise<void> {
		requireOffThreadFfi("tcp", "writeFrame");
		return this.#writes.run(frame, (owned) =>
			this.#ffi.use(async (raw) => {
				await this.#writeDiagnostic.check("write frame", (error, cap, errorLen) =>
					tcpS.glowcap_tcp_conn_write_frame(
						raw,
						owned.argument(),
						error,
						cap,
						errorLen,
					));
			}));
	}
}

/** A bound TCP listener. Closed on `close` / `[Symbol.dispose]`. */
export class Listener {
	readonly #ffi: FfiHandle;
	readonly #parent: FfiParent<Connection | Listener>;
	readonly #accepts = new SingleFlight("tcp accept");
	readonly #acceptDiagnostic = new FfiDiagnostic("tcp");
	constructor(raw: Ptr, parent: FfiParent<Connection | Listener>) {
		this.#parent = parent;
		this.#ffi = new FfiHandle(
			"tcp listener",
			raw,
			(p) => tcpS.glowcap_tcp_listener_shutdown(p),
			(p) => tcpS.glowcap_tcp_listener_release(p),
			(retirement) => this.#parent.retire(this, retirement),
		);
		if (!parent.adopt(this)) throw new Error("tcp netlayer is released");
	}
	close(): void {
		this.#ffi.close();
	}
	[Symbol.dispose](): void {
		this.close();
	}
	port(): number {
		const out = new Uint8Array(2);
		checkTcp(tcpS.glowcap_tcp_listener_port(this.#ffi.borrow(), out));
		return new DataView(out.buffer).getUint16(0, true);
	}
	/** Borrowed listening descriptor for integration with an external reactor.
	 * The listener owns it; do not close it or retain it after `close`. */
	readinessFd(): number {
		const out = new Uint8Array(4);
		checkTcp(tcpS.glowcap_tcp_listener_readiness_fd(this.#ffi.borrow(), out));
		return new DataView(out.buffer).getInt32(0, true);
	}
	accept(
		codec: Codec = "syrup",
		maxFrameBytes = RAW_TRANSPORT_DEFAULT_FRAME_CAP,
		options?: StreamOptions,
	): Promise<Connection> {
		requireOffThreadFfi("tcp", "accept");
		const frameLimit = checkedMaxFrameBytes(maxFrameBytes);
		return this.#accepts.run(() =>
			this.#ffi.use(async (raw) => {
				const out = new Uint8Array(8);
				await this.#acceptDiagnostic.check("accept", (error, cap, errorLen) =>
					tcpS.glowcap_tcp_accept(
						raw,
						options == null ? null : encodeStreamOptions(options),
						codecId(codec),
						BigInt(frameLimit),
						out,
						error,
						cap,
						errorLen,
					));
				return new Connection(outPointer(out), this.#parent, frameLimit);
			})
		);
	}
}

/** Owns the blocking-TCP I/O backend; outlives the connections made from it. */
export class Netlayer {
	readonly #ffi: FfiParent<Connection | Listener>;
	constructor(config: Config = {}) {
		requireOffThreadFfi("tcp", "FFI transport lifecycle");
		const out = new Uint8Array(8);
		checkTcp(tcpS.glowcap_tcp_netlayer_new(encodeConfig(config), out));
		const ptr = outPointer(out);
		this.#ffi = new FfiParent(
			"tcp netlayer",
			ptr,
			(p) => tcpS.glowcap_tcp_netlayer_shutdown(p),
			(p) => tcpS.glowcap_tcp_netlayer_release(p),
		);
	}

	release(): void {
		this.#ffi.close();
	}
	[Symbol.dispose](): void {
		this.release();
	}
	async [Symbol.asyncDispose](): Promise<void> {
		this.release();
		await this.#ffi.waitClosed();
	}
	/** Bind plain `tcp`. */
	listen(host: string, port = 0): Listener {
		const h = new TextEncoder().encode(host);
		const out = new Uint8Array(8);
		checkTcp(
			tcpS.glowcap_tcp_listen(this.#ffi.borrow(), h, BigInt(h.length), port, out),
		);
		return new Listener(outPointer(out), this.#ffi);
	}
	/** Dial plain `tcp`. */
	connect(
		host: string,
		port: number,
		codec: Codec = "syrup",
		maxFrameBytes = RAW_TRANSPORT_DEFAULT_FRAME_CAP,
		options?: StreamOptions,
	): Promise<Connection> {
		requireOffThreadFfi("tcp", "connect");
		const frameLimit = checkedMaxFrameBytes(maxFrameBytes);
		const h = new TextEncoder().encode(host);
		return this.#ffi.use(async (raw) => {
			const out = new Uint8Array(8);
			await checkDiagnosedCall(
				"tcp",
				"connect",
				(error, cap, errorLen) =>
					tcpS.glowcap_tcp_connect(
						raw,
						h,
						BigInt(h.length),
						port,
						options == null ? null : encodeStreamOptions(options),
						codecId(codec),
						BigInt(frameLimit),
						out,
						error,
						cap,
						errorLen,
					),
			);
			return new Connection(outPointer(out), this.#ffi, frameLimit);
		});
	}
}

/** Install this archive's provider package for the profiles `config` names, once per driver.
 * Registration acquires the FFI lease before this function drops the
 * construction reference; no binding-side owner is retained. */
export function installProvider(loop: ProviderTarget, config: Config = {}): void {
	const out = new Uint8Array(8);
	checkTcp(tcpS.glowcap_tcp_netlayer_new(encodeConfig(config), out));
	const raw = outPointer(out);
	try {
		const packageBytes = new Uint8Array(TRANSPORT_PROVIDER_SIZE);
		checkTcp(tcpS.glowcap_tcp_transport_provider(raw, packageBytes));
		loop.installProvider((register) => register(packageBytes));
	} finally {
		// This is a reference drop, not connection shutdown. On success the driver
		// owns the remaining lease; on failure this retires the uninstalled runtime.
		tcpS.glowcap_tcp_netlayer_release(raw);
	}
}

/** Configure this archive's provider package for `connect`: the profiles `config` names, `noise-tcp` alone by
 * default. */
export function provider(config: Config = {}): import("@glowcap/runtime").DriverProvider {
	return {
		install(loop) {
			installProvider(loop, config);
			return Promise.resolve();
		},
	};
}
