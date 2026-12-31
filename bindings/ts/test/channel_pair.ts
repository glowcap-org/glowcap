// In-memory session channels and a real-time bound, shared by the session tests.
import type { Channel } from "../runtime/session.ts";

/** One direction of an in-memory stream that holds at most `capacity` bytes,
 * so a writer waits until the reader takes what is buffered. */
class Pipe {
	readonly #capacity: number;
	#chunks: Array<{ data: Uint8Array; delivered: (() => void) | undefined }> = [];
	#size = 0;
	#closed = false;
	#waiters: Array<() => void> = [];

	constructor(capacity: number) {
		this.#capacity = capacity;
	}

	async write(data: Uint8Array, delivered?: () => void): Promise<void> {
		let offset = 0;
		while (offset < data.length) {
			if (this.#closed) throw new Error("pipe closed");
			const room = this.#capacity - this.#size;
			if (room === 0) {
				await this.#changed();
				continue;
			}
			const end = Math.min(data.length, offset + room);
			this.#chunks.push({
				data: data.slice(offset, end),
				delivered: end === data.length ? delivered : undefined,
			});
			this.#size += end - offset;
			offset = end;
			this.#wake();
		}
	}

	async read(): Promise<Uint8Array | null> {
		while (true) {
			const chunk = this.#chunks.shift();
			if (chunk != null) {
				this.#size -= chunk.data.length;
				this.#wake();
				// The current read has taken this chunk. A callback can change the
				// next read even when no reader was parked when the write arrived.
				chunk.delivered?.();
				return chunk.data;
			}
			if (this.#closed) return null;
			await this.#changed();
		}
	}

	close(): void {
		this.#closed = true;
		this.#wake();
	}

	#changed(): Promise<void> {
		return new Promise((resolve) => this.#waiters.push(resolve));
	}

	#wake(): void {
		const waiters = this.#waiters;
		this.#waiters = [];
		for (const resolve of waiters) resolve();
	}
}

/** A channel whose write side can end alone. The partner reads what is
 * buffered and then the end of the stream. */
export interface PairedChannel extends Channel {
	/** For a nonempty write, call `delivered` after its last chunk is taken,
	 * before that read resolves and before the partner can start another. */
	write(data: Uint8Array, delivered?: () => void): Promise<void>;
	endWrites(): void;
}

export function channelPair(capacity: number): [PairedChannel, PairedChannel] {
	const forward = new Pipe(capacity);
	const backward = new Pipe(capacity);
	const end = (inbound: Pipe, outbound: Pipe): PairedChannel => ({
		read: () => inbound.read(),
		write: (data, delivered) => outbound.write(data, delivered),
		close: () => {
			inbound.close();
			outbound.close();
		},
		endWrites: () => outbound.close(),
	});
	return [end(backward, forward), end(forward, backward)];
}

// Kept from before any test replaces it, so `within` waits in real time.
const realSetTimeout = globalThis.setTimeout;

export async function within<T>(promise: Promise<T>, milliseconds: number, label: string): Promise<T> {
	let timer: ReturnType<typeof setTimeout> | undefined;
	try {
		return await Promise.race([
			promise,
			new Promise<T>((_resolve, reject) => {
				timer = realSetTimeout(() => reject(new Error(`${label} timed out`)), milliseconds);
			}),
		]);
	} finally {
		clearTimeout(timer);
	}
}

/** Run `body` with a clock whose timers each wait at most 20 ms: the time a
 * timer asked for passes on `performance.now` when it fires. Returns the
 * virtual milliseconds `body` took. */
export async function withVirtualClock(body: () => Promise<void>): Promise<number> {
	const realNow = performance.now;
	const started = realNow.call(performance);
	let now = started;
	performance.now = () => now;
	const install = (value: unknown) =>
		Object.defineProperty(globalThis, "setTimeout", { value, configurable: true, writable: true });
	install((handler: () => void, delay = 0) => {
		const due = now + delay;
		return realSetTimeout(() => {
			now = Math.max(now, due);
			handler();
		}, Math.min(delay, 20));
	});
	try {
		await body();
	} finally {
		install(realSetTimeout);
		performance.now = realNow;
	}
	return now - started;
}
