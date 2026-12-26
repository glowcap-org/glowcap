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
 * descriptor belongs to its loop, and the parker owns and closes only the dup.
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
	#running = false;
	#pipe: { read: number; write: number } | null = null;
	#woken = false;

	constructor(calls: typeof parkerLibc) {
		this.#calls = calls;
	}

	duplicate(fd: number): number {
		const dup = this.#calls().dup(fd);
		if (dup < 0) {
			throw new GlowcapError(IO, "dup of the loop readiness descriptor failed");
		}
		return dup;
	}

	join(loop: ParkedDriverLoop, dup: number, failed: (error: unknown) => void): Promise<void> {
		this.#pipe ??= this.#openPipe();
		const { promise: gone, resolve: exited } = Promise.withResolvers<void>();
		this.#rows.push({ loop, dup, exited, failed });
		if (!this.#running) {
			this.#running = true;
			void this.#run();
		} else {
			// The parker is mid-cycle on the previous set, so it rebuilds with
			// this row included rather than a quantum later.
			this.wake();
		}
		return gone;
	}

	/** End the poll in flight, so the parker reads each row's exit flag and
	 * rebuilds its set now. At most one byte is in the pipe, so the write never
	 * blocks. A refused write costs one park quantum and nothing else. */
	wake(): void {
		const pipe = this.#pipe;
		if (pipe == null || this.#woken) return;
		this.#woken = this.#calls().write(pipe.write, new Uint8Array(1), 1n) === 1n;
	}

	#openPipe(): { read: number; write: number } {
		const ends = new Int32Array(2);
		if (this.#calls().pipe(new Uint8Array(ends.buffer)) !== 0) {
			throw new GlowcapError(IO, "pipe for the loop parker failed");
		}
		return { read: ends[0], write: ends[1] };
	}

	/** Park until no loop is left. Every row leaves through the one exit at
	 * the end, in the same turn that clears `#running`, so a loop that joins
	 * during the last poll leaves with the others and the next join starts a
	 * new run. */
	async #run(): Promise<void> {
		let failure: unknown = null;
		try {
			await this.#park();
		} catch (error) {
			failure = error;
		}
		this.#running = false;
		for (const row of this.#rows.splice(0)) {
			if (failure != null) row.failed(failure);
			this.#calls().close(row.dup);
			row.exited();
		}
	}

	async #park(): Promise<void> {
		let pollFailures = 0;
		while (this.#rows.length > 0) {
			for (let i = this.#rows.length - 1; i >= 0; i--) {
				const row = this.#rows[i];
				if (row.loop.parkWantsExit()) {
					this.#rows.splice(i, 1);
					this.#calls().close(row.dup);
					row.exited();
				}
			}
			const rows = [...this.#rows];
			if (rows.length === 0) break;
			// pollfd rows: { fd: i32, events: i16, revents: i16 }. The parker's
			// own pipe is the last row.
			const descriptors = [...rows.map((row) => row.dup), this.#pipe?.read ?? -1];
			const set = new Uint8Array(8 * descriptors.length);
			const view = new DataView(set.buffer);
			descriptors.forEach((descriptor, i) => {
				view.setInt32(8 * i, descriptor, true);
				view.setInt16(8 * i + 4, 1, true); // POLLIN
				view.setInt16(8 * i + 6, 0, true);
			});
			const n = await this.#calls().poll(set, BigInt(descriptors.length), PARK_MS);
			if (this.#woken && this.#pipe != null) {
				// The byte was written before this turn, so the read returns at once.
				this.#calls().read(this.#pipe.read, new Uint8Array(1), 1n);
				this.#woken = false;
			}
			if (n >= 0) pollFailures = 0;
			else if (++pollFailures > POLL_FAILURES_MAX) {
				throw new GlowcapError(IO, "poll of loop readiness descriptors failed");
			}
			for (const row of rows) {
				if (row.loop.parkWantsExit()) continue;
				try {
					row.loop.stepFromPark();
				} catch (error) {
					row.failed(error);
				}
			}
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
