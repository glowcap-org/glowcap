import { IO } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { ffi, type Symbols } from "../internal/ffi/runtime.ts";
import { ab } from "../internal/seam.ts";

/** How long one off-thread park waits before stepping anyway. A wake (or any
 * readiness) returns early. A loop that fails sets its exit flag without a
 * wake, and the parker reads that flag when the park returns. */
const PARK_MS = 1_000;

/** How many polls in a row may fail before the parker gives its loops the
 * failure. `poll` fails whenever a signal lands on the thread running it, and
 * `errno` on that thread is out of this binding's reach, so one failure
 * cannot be told from a lasting one. A lasting failure returns at once each
 * time, so it reaches this bound without a wait. */
const POLL_FAILURES_MAX = 8;

export interface ParkedDriverLoop {
	parkWake(): void;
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
 * `calls` answers `dup(2)`, `close(2)` and `poll(2)`. It runs on each use, so
 * libc opens at the first park. */
export class Parker {
	readonly #calls: () => Symbols;
	readonly #rows: ParkedRow[] = [];
	#running = false;

	constructor(calls: () => Symbols) {
		this.#calls = calls;
	}

	duplicate(fd: number): number {
		const dup = Number(this.#calls().dup(fd));
		if (dup < 0) {
			throw new GlowcapError(IO, "dup of the loop readiness descriptor failed");
		}
		return dup;
	}

	join(loop: ParkedDriverLoop, dup: number, failed: (error: unknown) => void): Promise<void> {
		let exited!: () => void;
		const gone = new Promise<void>((resolve) => (exited = resolve));
		this.#rows.push({ loop, dup, exited, failed });
		if (!this.#running) {
			this.#running = true;
			void this.#run();
		} else {
			// The parker is mid-cycle on the previous set; wake any polled member
			// so it rebuilds with this row included rather than a quantum later.
			this.#rows[0]?.loop.parkWake();
		}
		return gone;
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
			// pollfd rows: { fd: i32, events: i16, revents: i16 }.
			const set = new Uint8Array(8 * rows.length);
			const view = new DataView(set.buffer);
			rows.forEach((row, i) => {
				view.setInt32(8 * i, row.dup, true);
				view.setInt16(8 * i + 4, 1, true); // POLLIN
				view.setInt16(8 * i + 6, 0, true);
			});
			const n = Number(await this.#calls().poll(ab(set), BigInt(rows.length), PARK_MS));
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

let libc: Symbols | null = null;

export function parkerLibc(): Symbols {
	if (libc === null) {
		const name = ffi.libSuffix() === "dylib" ? "libSystem.B.dylib" : "libc.so.6";
		libc = ffi.dlopen(name, {
			dup: { parameters: ["i32"], result: "i32" },
			close: { parameters: ["i32"], result: "i32" },
			poll: { parameters: ["buffer", "usize", "i32"], result: "i32", nonblocking: true },
		});
	}
	return libc;
}
