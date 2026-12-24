/** Runtime-owned readiness and byte-channel projection for iroh. */

import { Socket } from "node:net";
import { type Channel, GlowcapError } from "@glowcap/runtime";
import {
	CLOSED,
	ffi,
	IROH_EV_ACCEPT,
	IROH_EV_CLOSED,
	IROH_EV_CONNECT,
	IROH_EV_READABLE,
	IROH_EV_WRITABLE,
	IROH_READY_EVENT_SIZE,
	type Symbols,
	WOULD_BLOCK,
} from "@glowcap/runtime/ffi";
import { BINDING_IROH_READ_CHUNK_BYTES, BINDING_READINESS_DRAIN_CAP } from "@glowcap/abi";
import { IrohConnection, IrohNetlayer } from "./ffi_archive.ts";

const READ_CHUNK = BINDING_IROH_READ_CHUNK_BYTES;

// ── The iroh readiness dispatcher (ADR-0019) ─────────────────────────────────

const DRAIN_READY_CAP = BINDING_READINESS_DRAIN_CAP;

// `dup(2)` from libc, opened lazily. The readiness fd is owned by the netlayer;
// the loop's `node:net` socket owns and closes *its own* dup on teardown, so the
// netlayer's fd is never closed out from under it.
let libc: Symbols | null = null;
function dupFd(fd: number): number {
	if (libc === null) {
		const name = ffi.libSuffix() === "dylib" ? "libSystem.B.dylib" : "libc.so.6";
		libc = ffi.dlopen(name, { dup: { parameters: ["i32"], result: "i32" } });
	}
	const d = libc.dup(fd);
	if (d < 0) throw new Error("dup of the iroh readiness fd failed");
	return d;
}

/** Per-connection readiness state. A loop connection is single-owner (one task
 * drives it), so at most one task waits for readable and one for writable; a
 * `*Pending` flag holds an edge that arrived before its waiter so no wakeup is
 * lost. */
interface ConnWaiters {
	conn: IrohConnection;
	readable: ((retry: boolean) => void) | null;
	writable: (() => void) | null;
	readablePending: boolean;
	writablePending: boolean;
	closed: boolean;
}

interface DialWaiter {
	resolve: (conn: IrohConnection) => void;
	reject: (error: unknown) => void;
}

/** The per-netlayer readiness dispatcher for the iroh loop surface (ADR-0019).
 *
 * It parks the event loop on the netlayer's single readiness fd (a `node:net`
 * socket over a dup of it) and, when the fd signals, drains the pending records
 * and fans each out to the connection (or accept) waiting on it. The drain
 * touches only the endpoint, never a per-connection buffer, so a connection can
 * be released at any time without racing a read. `close` destroys the socket
 * (closing its dup) and wakes every waiter, so the caller can then free the
 * netlayer with no callback still touching it. The Deno sibling of the Python
 * binding's `_IrohLoop` and Zig's `driver.HostRuntime` over
 * `iroh.MultiplexedAdapter`. */
export class IrohLoop {
	#netlayer: IrohNetlayer;
	#conns = new Map<bigint, ConnWaiters>();
	#dials = new Map<bigint, DialWaiter>();
	#nextRequest = 1n;
	#closed = false;
	// The error that ended the loop. Its readers, writers, and dials all report it.
	#failure: { error: unknown } | null = null;
	#socket: Socket | null = null;
	// Reused across `drain_ready` calls; held by the dispatcher so it stays live
	// for the duration of the FFI call that borrows it.
	#buf = new Uint8Array(DRAIN_READY_CAP * IROH_READY_EVENT_SIZE);

	constructor(netlayer: IrohNetlayer) {
		this.#netlayer = netlayer;
	}

	/** Register the readiness fd with the event loop (idempotent). */
	start(): void {
		if (this.#socket !== null || this.#closed) return;
		const dup = dupFd(this.#netlayer.readinessFd());
		// A read-only socket over the dup: 'data' fires whenever the sidecar posts a
		// wakeup byte, which is our cue to drain the record queue.
		this.#socket = new Socket({ fd: dup, readable: true, writable: false });
		this.#socket.on("data", () => this.#onReady());
		this.#socket.on("error", (error) => this.#fail(error)); // endpoint faulted
		// Drain anything already queued before the first wakeup.
		this.#onReady();
	}

	register(conn: IrohConnection): void {
		this.#conns.set(conn.key(), {
			conn,
			readable: null,
			writable: null,
			readablePending: false,
			writablePending: false,
			closed: false,
		});
	}

	dial(nodeId: string, addrHints: string): Promise<IrohConnection> {
		const requestId = this.#nextRequest++;
		return new Promise<IrohConnection>((resolve, reject) => {
			// Nothing settles a dial once the loop has ended.
			this.throwIfFailed();
			if (this.#closed) throw new GlowcapError(CLOSED, "iroh loop closed");
			this.#dials.set(requestId, { resolve, reject });
			try {
				this.#netlayer.startConnect(requestId, nodeId, addrHints);
			} catch (error) {
				this.#dials.delete(requestId);
				reject(error);
			}
		});
	}

	unregister(conn: IrohConnection): void {
		const w = this.#conns.get(conn.key());
		if (w != null) this.#wakeClosed(w);
		this.#conns.delete(conn.key());
	}

	get closed(): boolean {
		return this.#closed;
	}

	/** Throw the error that ended the loop, if one did. */
	throwIfFailed(): void {
		if (this.#failure !== null) throw this.#failure.error;
	}

	/** Resolve true to probe the sidecar again, false to stop reading. */
	waitReadable(conn: IrohConnection): Promise<boolean> {
		const w = this.#conns.get(conn.key());
		if (w == null || w.closed) return Promise.resolve(false);
		if (w.readablePending) {
			w.readablePending = false;
			return Promise.resolve(true);
		}
		return new Promise<boolean>((res) => {
			w.readable = res;
		});
	}

	/** Resolve true to try the write again, false once this side closed. */
	waitWritable(conn: IrohConnection): Promise<boolean> {
		const w = this.#conns.get(conn.key());
		if (w == null || w.closed) return Promise.resolve(false);
		if (w.writablePending) {
			w.writablePending = false;
			return Promise.resolve(true);
		}
		return new Promise<boolean>((res) => {
			w.writable = () => res(!w.closed);
		});
	}

	/** Stop the loop (destroying its readiness socket, closing the dup), wake every
	 * waiter so parked pumps unwind, and release the sidecar handle of every
	 * connection still registered here. The caller releases the netlayer after this
	 * returns. The C ABI requires every connection released before its
	 * netlayer (`destroyConn` dereferences the netlayer). A dialing pump
	 * unregisters and releases its one connection before it calls this, so the
	 * release below is a no-op for it; a server's shared loop still holds every
	 * accepted connection that no per-connection close reached, so releasing them
	 * here, while the netlayer is still alive, keeps the server's
	 * `netlayer.release()` from freeing memory those connections still point at.
	 * Each connection's own `close` is idempotent with this. */
	close(): void {
		if (this.#closed) return;
		this.#closed = true;
		this.#shutdownSocket();
		for (const w of this.#conns.values()) {
			this.#wakeClosed(w);
			w.conn.release();
		}
		this.#conns.clear();
		for (const [requestId, waiter] of this.#dials) {
			try {
				this.#netlayer.cancelConnect(requestId);
			} catch {
				// Endpoint shutdown owns the terminal row.
			}
			waiter.reject(this.#failure === null ? new GlowcapError(CLOSED, "iroh loop closed") : this.#failure.error);
		}
		this.#dials.clear();
	}

	/** End the loop because its endpoint faulted. */
	#fail(error: unknown): void {
		if (this.#closed) return;
		this.#failure = { error };
		this.close();
	}

	#shutdownSocket(): void {
		if (this.#socket !== null) {
			this.#socket.destroy();
			this.#socket = null;
		}
	}

	#wakeClosed(w: ConnWaiters): void {
		w.closed = true;
		if (w.readable !== null) {
			const r = w.readable;
			w.readable = null;
			r(false);
		}
		if (w.writable !== null) {
			const r = w.writable;
			w.writable = null;
			r();
		}
	}

	// The event loop calls this whenever the readiness socket has data. Drain the
	// queue in batches until a short count (a deeper queue than one drain holds is
	// never stranded), dispatching each record. A fault means the endpoint was
	// closed under us, stop watching the fd.
	#onReady(): void {
		if (this.#closed) return;
		const dv = new DataView(this.#buf.buffer);
		while (true) {
			let n: number;
			try {
				n = this.#netlayer.drainReady(this.#buf, DRAIN_READY_CAP);
			} catch (error) {
				this.#fail(error);
				return;
			}
			for (let i = 0; i < n; i++) {
				const off = i * IROH_READY_EVENT_SIZE;
				this.#dispatch(dv.getBigUint64(off, true), dv.getUint32(off + 8, true));
			}
			if (n < DRAIN_READY_CAP) return;
		}
	}

	#dispatch(subject: bigint, events: number): void {
		if ((events & IROH_EV_ACCEPT) !== 0) {
			// An accept record carries no connection for this loop to route.
			return;
		}
		if ((events & IROH_EV_CONNECT) !== 0) {
			const waiter = this.#dials.get(subject);
			this.#dials.delete(subject);
			try {
				const conn = this.#netlayer.finishConnect(subject);
				if (waiter == null) conn.release();
				else waiter.resolve(conn);
			} catch (error) {
				waiter?.reject(error);
			}
			return;
		}
		const w = this.#conns.get(subject);
		if (w == null) return; // a record for an already-released connection
		// A closed record only wakes the waiters. The sidecar answers their next
		// try with buffered bytes, a clean end, or the fault.
		if ((events & (IROH_EV_READABLE | IROH_EV_CLOSED)) !== 0) {
			if (w.readable !== null) {
				const r = w.readable;
				w.readable = null;
				r(true);
			} else {
				w.readablePending = true;
			}
		}
		if ((events & (IROH_EV_WRITABLE | IROH_EV_CLOSED)) !== 0) {
			if (w.writable !== null) {
				const r = w.writable;
				w.writable = null;
				r();
			} else {
				w.writablePending = true;
			}
		}
	}
}

/** The iroh transport: a non-blocking `IrohConnection` driven by an `IrohLoop`
 * (ADR-0019), reshaped into the byte transport a `Session`'s serve loop
 * reads. `read` sources raw inbound bytes through the sidecar's non-blocking
 * `try_read`: the readiness loop, not a parked blocking read, decides when
 * bytes are available, and the host's stream delimiter frames them above.
 * `write` goes through the non-blocking `try_write`, re-arming on the next
 * writable record when the sidecar buffer is full (the serve loop's FLUSH
 * drain serializes the writes, so the retry never interleaves frames).
 *
 * Lifetime: a server-accepted transport borrows the server's loop and
 * netlayer; a dialing transport minted its own netlayer and loop (`ownsLoop`)
 * and tears both down on close. No call ever parks on this connection, so
 * `close` cannot race a parked read (the teardown hazard a blocking pump
 * would have). */
export class IrohChannel implements Channel {
	#conn: IrohConnection;
	#loop: IrohLoop;
	#ownsLoop: boolean;
	#ownedNetlayer: IrohNetlayer | null;
	#readBuf = new Uint8Array(READ_CHUNK);
	#closePromise: Promise<void> | null = null;

	constructor(
		conn: IrohConnection,
		loop: IrohLoop,
		ownedNetlayer: IrohNetlayer | null = null,
		ownsLoop = false,
	) {
		this.#conn = conn;
		this.#loop = loop;
		this.#ownsLoop = ownsLoop;
		this.#ownedNetlayer = ownedNetlayer;
	}

	async read(): Promise<Uint8Array | null> {
		while (true) {
			// Local teardown and a failed loop both release the connection, so
			// neither may reach the probe.
			this.#loop.throwIfFailed();
			if (this.#closePromise != null || this.#loop.closed) return null;
			// Probe before parking on every read. Buffered bytes need no new
			// readiness signal, and a busy peer cannot grow this result.
			const n = this.#conn.tryReadInto(this.#readBuf);
			if (n === CLOSED) return null;
			if (n !== WOULD_BLOCK) return this.#readBuf.slice(0, n);
			if (!(await this.#loop.waitReadable(this.#conn))) {
				this.#loop.throwIfFailed();
				return null;
			}
		}
	}

	async write(data: Uint8Array): Promise<void> {
		let offset = 0;
		while (offset < data.length) {
			this.#loop.throwIfFailed();
			const n = this.#conn.tryWrite(data.subarray(offset));
			if (n !== WOULD_BLOCK) {
				offset += n;
				continue;
			}
			if (!(await this.#loop.waitWritable(this.#conn))) {
				this.#loop.throwIfFailed();
				throw new Error("iroh connection closed while writing");
			}
		}
	}

	close(): Promise<void> {
		if (this.#closePromise != null) return this.#closePromise;
		// Drop the routing entry first so no further readiness record resolves a
		// waiter on this connection, then free the sidecar connection.
		this.#loop.unregister(this.#conn);
		this.#conn.release();
		if (this.#ownsLoop) {
			// The dialing transport owns the loop and netlayer: stop the loop
			// (destroying its readiness socket) before releasing the netlayer, so
			// no callback is still touching the endpoint when it is freed.
			this.#loop.close();
			this.#closePromise = this.#ownedNetlayer?.release() ?? Promise.resolve();
		} else {
			this.#closePromise = Promise.resolve();
		}
		return this.#closePromise;
	}
}
