import { IO } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { libcLoader } from "../internal/ffi/runtime.ts";

/** How long one off-thread park waits before stepping anyway. A wake (or any
 * readiness) returns early. */
const PARK_MS = 1_000;

/** How many polls in a row may fail before the parker gives its loops the
 * failure. `poll` fails whenever a signal lands on the thread running it, and
 * `errno` on that thread is out of this binding's reach, so one failure
 * cannot be told from a lasting one. A lasting failure returns at once each
 * time, so it reaches this bound without a wait. */
const POLL_FAILURES_MAX = 8;

export interface ParkedDriverLoop {
	parkWantsExit(): boolean;
	stepFromPark(): void;
}

interface ParkedRow {
	loop: ParkedDriverLoop;
	dup: number;
	exited: () => void;
	failed: (error: unknown) => void;
}

/** One off-thread `poll(2)` over every loop that joined. The readiness
 * descriptor belongs to its loop. The parker owns the duplicate until exit.
 * `calls` answers the libc calls below. It runs on each use, so libc opens at
 * the first park.
 *
 * The parker polls a pipe of its own beside the loops' descriptors, and `wake`
 * writes to it. Only the parker reads that pipe. A loop's own descriptor is
 * drained by that loop's steps, so a byte sent there to end the poll can be
 * gone before the polling thread looks. */
export class Parker {
	readonly #calls: typeof parkerLibc;
	readonly #rows: ParkedRow[] = [];
	#pipe: Int32Array | null = null;
	readonly #byte = new Uint8Array(1);
	#woken = false;

	constructor(calls: typeof parkerLibc) {
		this.#calls = calls;
	}

	join(loop: ParkedDriverLoop, fd: number, failed: (error: unknown) => void): Promise<void> {
		const calls = this.#calls();
		const { promise, resolve: exited } = Promise.withResolvers<void>();
		const dup = calls.dup(fd);
		if (dup < 0) throw new GlowcapError(IO, "dup of the loop readiness descriptor failed");
		const row = { loop, dup, exited, failed };
		if (this.#pipe == null) {
			const pipe = new Int32Array(2);
			if (calls.pipe(new Uint8Array(pipe.buffer)) !== 0) {
				calls.close(dup);
				throw new GlowcapError(IO, "pipe for the loop parker failed");
			}
			this.#pipe = pipe;
			this.#rows.push(row);
			void this.#run(pipe);
		} else {
			this.#rows.push(row);
			this.wake();
		}
		return promise;
	}

	/** Only one byte may be outstanding, so the write cannot fill the pipe. */
	wake(): void {
		if (this.#pipe != null && !this.#woken) {
			this.#woken = this.#calls().write(this.#pipe[1], this.#byte, 1n) === 1n;
		}
	}

	/** The last row and the pipe leave in one turn. A new join can never
	 * attach to a poll that has already returned for good. */
	async #run(pipe: Int32Array): Promise<void> {
		const calls = this.#calls();
		let pollFailures = 0;
		let set: Uint8Array | null = null;
		let failure: unknown;
		try {
			while (true) {
				for (let i = this.#rows.length - 1; i >= 0; i--) {
					const row = this.#rows[i];
					if (row.loop.parkWantsExit()) {
						this.#rows.splice(i, 1);
						set = null;
						calls.close(row.dup);
						row.exited();
					}
				}
				// Only this task removes rows. Joins append during poll.
				const count = this.#rows.length;
				if (count === 0) return;
				// poll only overwrites revents. Rebuild after a removal or join.
				if (set == null || set.length !== 8 * (count + 1)) {
					set = new Uint8Array(8 * (count + 1));
					const view = new DataView(set.buffer);
					for (let i = 0; i <= count; i++) {
						view.setInt32(8 * i, i === count ? pipe[0] : this.#rows[i].dup, true);
						view.setInt16(8 * i + 4, 1, true); // POLLIN
					}
				}
				const n = await calls.poll(set, BigInt(count + 1), PARK_MS);
				if (this.#woken && calls.read(pipe[0], this.#byte, 1n) !== 1n) {
					throw new GlowcapError(IO, "read of the loop parker wake pipe failed");
				}
				this.#woken = false;
				if (n >= 0) pollFailures = 0;
				else if (++pollFailures > POLL_FAILURES_MAX) {
					throw new GlowcapError(IO, "poll of loop readiness descriptors failed");
				}
				for (let i = 0; i < count; i++) {
					const row = this.#rows[i];
					if (row.loop.parkWantsExit()) continue;
					try {
						row.loop.stepFromPark();
					} catch (error) {
						row.failed(error);
					}
				}
			}
		} catch (error) {
			failure = error;
		} finally {
			this.#pipe = null;
			this.#woken = false;
			calls.close(pipe[0]);
			calls.close(pipe[1]);
		}
		for (const row of this.#rows.splice(0)) {
			calls.close(row.dup);
			row.failed(failure);
			row.exited();
		}
	}
}

export const parkerLibc = libcLoader({
	dup: { parameters: ["i32"], result: "i32" },
	close: { parameters: ["i32"], result: "i32" },
	poll: { parameters: ["buffer", "usize", "i32"], result: "i32", nonblocking: true },
	pipe: { parameters: ["buffer"], result: "i32" },
	read: { parameters: ["i32", "buffer", "usize"], result: "i64" },
	write: { parameters: ["i32", "buffer", "usize"], result: "i64" },
});

/** The process's one parker, shared by every loop. */
export const parker = new Parker(parkerLibc);
