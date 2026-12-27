import { IO } from "@glowcap/abi";
import { GlowcapError } from "../errors.ts";
import { ffi, libcLoader } from "../internal/ffi/runtime.ts";

/** Revisit even quiet loops this often. Traffic on another loop must not
 * postpone the fallback pass. Driver deadlines have their own timers. */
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

// Each pollfd is an int descriptor and two shorts, events and revents.
// The kernel writes only revents, so keep this storage until membership changes.
function pollSet(rows: readonly ParkedRow[], wake: number) {
	const bytes = new Uint8Array(8 * (rows.length + 1));
	const view = new DataView(bytes.buffer);
	for (let i = 0; i <= rows.length; i++) {
		view.setInt32(8 * i, i === rows.length ? wake : rows[i].dup, true);
		view.setInt16(8 * i + 4, 1, true); // POLLIN
	}
	return { bytes, view, count: rows.length };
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
		let set: ReturnType<typeof pollSet> | null = null;
		let sweepAt = performance.now() + PARK_MS;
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
				if (set?.count !== count) set = pollSet(this.#rows, pipe[0]);
				const timeout = Math.max(0, Math.ceil(sweepAt - performance.now()));
				const n = await calls.poll(set.bytes, BigInt(count + 1), timeout);
				// One successful write owes exactly one byte. A signal can
				// interrupt the read without consuming it.
				for (let retry = 0; this.#woken; retry++) {
					const result = calls.read(pipe[0], this.#byte, 1n);
					if (result === 1n) this.#woken = false;
					else if (result >= 0n || retry >= POLL_FAILURES_MAX) {
						throw new GlowcapError(IO, "read of the loop parker wake pipe failed");
					}
				}
				if (n >= 0) pollFailures = 0;
				else if (++pollFailures > POLL_FAILURES_MAX) {
					throw new GlowcapError(IO, "poll of loop readiness descriptors failed");
				}
				// A failed poll has no valid revents. On success any event,
				// including hangup or error, belongs to the loop that owns the fd.
				const now = performance.now();
				const sweep = n <= 0 || now >= sweepAt;
				if (sweep) sweepAt = now + PARK_MS;
				for (let i = 0; i < count; i++) {
					if (!sweep && set.view.getInt16(8 * i + 6, true) === 0) continue;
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

const common = {
	close: { parameters: ["i32"], result: "i32" },
	poll: { parameters: ["buffer", "usize", "i32"], result: "i32", nonblocking: true },
	read: { parameters: ["i32", "buffer", "usize"], result: "i64" },
	write: { parameters: ["i32", "buffer", "usize"], result: "i64" },
} as const;

const linux = libcLoader({
	...common,
	fcntl: { parameters: ["i32", "i32", "i32"], result: "i32" },
	pipe2: { parameters: ["buffer", "i32"], result: "i32" },
});
const darwin = libcLoader({
	...common,
	dup: { parameters: ["i32"], result: "i32" },
	pipe: { parameters: ["buffer"], result: "i32" },
	ioctl: { parameters: ["i32", "usize"], result: "i32" },
});

type ParkCalls = Omit<ReturnType<typeof darwin>, "ioctl">;
let installed: ParkCalls | undefined;
export function parkerLibc(): ParkCalls {
	return installed ??= loadParkCalls();
}

function loadParkCalls(): ParkCalls {
	if (ffi.libSuffix() !== "dylib") {
		const calls = linux();
		const F_DUPFD_CLOEXEC = 1030;
		const O_CLOEXEC = 0o2000000;
		return {
			...calls,
			dup: (fd) => calls.fcntl(fd, F_DUPFD_CLOEXEC, 0),
			pipe: (out) => calls.pipe2(out, O_CLOEXEC),
		};
	}
	// Darwin has no pipe2. FIOCLEX takes no variadic argument, unlike
	// fcntl(F_SETFD), whose variadic ABI differs on Apple silicon.
	const calls = darwin();
	const FIOCLEX = 0x20006601n;
	const protect = (fd: number) => calls.ioctl(fd, FIOCLEX) === 0;
	return {
		...calls,
		dup: (fd) => {
			const copy = calls.dup(fd);
			if (copy < 0 || protect(copy)) return copy;
			calls.close(copy);
			return -1;
		},
		pipe: (out) => {
			if (out == null || calls.pipe(out) !== 0) return -1;
			const pair = new Int32Array(out.buffer, out.byteOffset, 2);
			if (protect(pair[0]) && protect(pair[1])) return 0;
			calls.close(pair[0]);
			calls.close(pair[1]);
			return -1;
		},
	};
}

/** Shared by the driver loops in this binding instance. */
export const parker = new Parker(parkerLibc);
