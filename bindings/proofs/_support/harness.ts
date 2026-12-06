// Shared process ownership for binding proof harnesses.
//
// A proof process is a tree, not one pid: Cargo, a shell client, or another
// harness may spawn the executable that holds sockets and identity
// state. Every child therefore runs behind `tools/run-with-timeout.py`, whose
// process-group contract is black-boxed by `zig build timeout-runner-test`.
// `runProof` owns those wrappers, races the whole scenario against its local
// diagnostic deadline, and joins every wrapper before it reports. A body fails
// by throwing `ProofFailure`. `runProofOrFail` reports that failure and exits
// after the join, and the SIGINT and SIGTERM listeners join and then exit with
// the signal's code. A timer never calls `Deno.exit` while children are live.
//
// A child that starts through `cargo` (`start`) suspends the deadline until
// its first sign of life, because Cargo waits on a lock another compile holds,
// as it does for the compile itself. Meanwhile the wrapper's fallback deadline
// bounds the child's whole tree, and the target runner's deadline bounds the
// test executable that Cargo starts. The deadline runs again once every such
// child has shown its sign of life, or its stdout has ended without one.
//
// Progress lines are held and printed when the proof fails or a SIGINT or
// SIGTERM stops it, so a passing proof prints nothing.

const held: string[] = [];

/** Hold one progress line for the report of a failure or a stop. */
export function progress(line: string): void {
	held.push(line);
}

function printHeld(): void {
	for (const line of held) console.log(line);
}

const TIMEOUT_WRAPPER = new URL("../../../tools/run-with-timeout.py", import.meta.url).pathname;

const CHILD_FALLBACK_DEADLINE = "5m";
const DEFAULT_KILL_GRACE_MS = 1_000;

export interface ChildOptions {
	args?: string[];
	cwd?: string | URL;
	env?: Record<string, string>;
	clearEnv?: boolean;
	stdin?: "piped" | "inherit" | "null";
	stdout?: "piped" | "inherit" | "null";
	stderr?: "piped" | "inherit" | "null";
}

export interface ProofRunOptions {
	deadlineMs: number;
	timeoutMessage: () => string;
	killGraceMs?: number;
}

export interface WatchOptions {
	/** Names the child in held progress lines and in a failure. */
	who: string;
	/** The stdout prefix that is the child's sign of life; any line when absent. */
	readyPrefix?: string;
	/** Sees every stdout line, including the sign of life. */
	onLine?: (line: string) => void;
}

export interface WatchedChild {
	child: Deno.ChildProcess;
	ready: () => Promise<string>;
	lines: Promise<void>;
}

export class ProofFailure extends Error {
	constructor(message: string) {
		super(message);
		this.name = "ProofFailure";
	}
}

export class ProofTimeout extends ProofFailure {
	constructor(message: string) {
		super(message);
		this.name = "ProofTimeout";
	}
}

function failureMessage(raised: unknown): string {
	return raised instanceof Error ? raised.message : String(raised);
}

/** The sole owner of every process tree a proof starts. */
export class ProofProcesses {
	readonly #killGrace: string;
	readonly #active = new Set<Deno.ChildProcess>();
	readonly #statuses = new WeakMap<Deno.ChildProcess, Promise<Deno.CommandStatus>>();
	#closed = false;
	#join: Promise<void> | undefined;
	#waiting = 0;
	#deadline: ReturnType<typeof setTimeout> | undefined;
	#deadlineMs = 0;
	#fail: ((failure: ProofFailure) => void) | undefined;
	#message: () => string = () => "";

	constructor(killGraceMs = DEFAULT_KILL_GRACE_MS) {
		if (!Number.isFinite(killGraceMs) || killGraceMs < 0) {
			throw new TypeError("proof child kill grace must be a finite nonnegative duration");
		}
		this.#killGrace = `${killGraceMs / 1_000}s`;
	}

	/** Start one command in a process group owned by the timeout wrapper. */
	spawn(command: string, options: ChildOptions = {}): Deno.ChildProcess {
		if (this.#closed) throw new ProofFailure("proof tried to spawn a child during teardown");
		const { args = [], ...stdio } = options;
		const child = new Deno.Command("python3", {
			...stdio,
			args: [
				TIMEOUT_WRAPPER,
				"--kill-after",
				this.#killGrace,
				CHILD_FALLBACK_DEADLINE,
				command,
				...args,
			],
		}).spawn();
		const status = child.status;
		this.#active.add(child);
		this.#statuses.set(child, status);
		status.then(
			() => this.#active.delete(child),
			() => this.#active.delete(child),
		);
		return child;
	}

	/** Start the deadline window `runProof` configured, from now. */
	#arm(): void {
		this.#suspend();
		if (this.#closed) return;
		this.#deadline = setTimeout(() => this.#fail?.(new ProofTimeout(this.#message())), this.#deadlineMs);
	}

	#suspend(): void {
		if (this.#deadline != null) clearTimeout(this.#deadline);
		this.#deadline = undefined;
	}

	/** Begin the deadline: after `ms` the proof fails through `fail` with `message`.
	 * A failure of a child's output pump ends the proof through the same path. */
	begin(ms: number, fail: (failure: ProofFailure) => void, message: () => string): void {
		this.#deadlineMs = ms;
		this.#fail = fail;
		this.#message = message;
		this.#arm();
	}

	/**
	 * Start a child and watch its stdout. A `cargo` child suspends the deadline
	 * until its sign of life: its first line, or with `readyPrefix` set only a
	 * line that starts with it, or the end of its stdout. The deadline arms when
	 * no `cargo` child is still waiting. `ready()` resolves with the text after the prefix (or the line),
	 * and throws `ProofFailure` if the child exited before printing it. `lines`
	 * settles when the child's stdout ends and never rejects: a pump failure
	 * fails the proof.
	 */
	start(command: string, options: ChildOptions, watch: WatchOptions): WatchedChild {
		const suspends = command.split("/").pop() === "cargo";
		const child = this.spawn(command, { ...options, stdout: "piped" });
		if (suspends) {
			this.#waiting++;
			this.#suspend();
		}
		let settle: (tail: string | null) => void = () => {};
		const first = new Promise<string | null>((resolve) => settle = resolve);
		let live = false;
		const signOfLife = (tail: string | null): void => {
			if (live) return;
			live = true;
			if (suspends && --this.#waiting === 0) this.#arm();
			settle(tail);
		};
		const { who, readyPrefix, onLine } = watch;
		const lines = pumpLines(child, who, (line) => {
			if (readyPrefix == null) signOfLife(line);
			else if (line.startsWith(readyPrefix)) signOfLife(line.slice(readyPrefix.length).trim());
			onLine?.(line);
		}).then(() => signOfLife(null), (raised) => {
			signOfLife(null);
			this.#fail?.(new ProofFailure(`${who} output failed: ${failureMessage(raised)}`));
		});
		return {
			child,
			lines,
			ready: async () => {
				const tail = await first;
				if (tail == null) throw new ProofFailure(`${who} exited before printing ${readyPrefix ?? "a line"}`);
				return tail;
			},
		};
	}

	/** The cached status promise whose settlement also retires ownership. */
	status(child: Deno.ChildProcess): Promise<Deno.CommandStatus> {
		const status = this.#statuses.get(child);
		if (status == null) throw new ProofFailure("proof does not own this child");
		return status;
	}

	/** Stop and join one child tree before the rest of the proof continues. */
	async stop(child: Deno.ChildProcess): Promise<Deno.CommandStatus> {
		const status = this.status(child);
		if (this.#active.has(child)) {
			try {
				child.kill("SIGTERM");
			} catch { /* already gone */ }
		}
		return await status;
	}

	/** Stop and join every live child tree. Every call waits for the same join. */
	close(): Promise<void> {
		if (this.#join != null) return this.#join;
		this.#closed = true;
		this.#suspend();
		const active = [...this.#active];
		for (const child of active) {
			try {
				child.kill("SIGTERM");
			} catch { /* already gone */ }
		}
		this.#join = Promise.all(active.map((child) => this.status(child))).then(() => {});
		return this.#join;
	}
}

const STOP_SIGNALS = [["SIGINT", 130], ["SIGTERM", 143]] as const;

/**
 * Run one complete proof under a diagnostic deadline and one process owner.
 * A SIGINT or SIGTERM joins every child, prints the held progress, and exits
 * with the signal's code. Reporting a failure is the caller's, after the join.
 */
export async function runProof<T>(
	options: ProofRunOptions,
	body: (processes: ProofProcesses) => Promise<T>,
): Promise<T> {
	const processes = new ProofProcesses(options.killGraceMs);
	const timedOut = new Promise<never>((_resolve, reject) => {
		processes.begin(options.deadlineMs, reject, options.timeoutMessage);
	});
	const listeners = STOP_SIGNALS.map(([signal, code]) => {
		const stop = () => {
			processes.close().finally(() => {
				printHeld();
				Deno.exit(code);
			});
		};
		Deno.addSignalListener(signal, stop);
		return () => Deno.removeSignalListener(signal, stop);
	});
	try {
		return await Promise.race([body(processes), timedOut]);
	} finally {
		try {
			await processes.close();
		} finally {
			for (const remove of listeners) remove();
		}
	}
}

/** Run a supervised proof, and report its failure and exit once every child is joined. */
export async function runProofOrFail<T>(
	options: ProofRunOptions,
	body: (processes: ProofProcesses) => Promise<T>,
): Promise<T> {
	try {
		return await runProof(options, body);
	} catch (raised) {
		printHeld();
		console.error(`FAIL: ${failureMessage(raised)}`);
		Deno.exit(1);
	}
}

// Read a child process's stdout line by line until a marker prefix appears,
// holding everything so a red run carries the child's own diagnostics, and
// resolve the line's tail. Failure throws into `runProof`.
export async function awaitMarker(
	child: Deno.ChildProcess,
	prefix: string,
	who: string,
): Promise<string> {
	const reader = child.stdout.pipeThrough(new TextDecoderStream()).getReader();
	let buffered = "";
	while (true) {
		const { value, done } = await reader.read();
		if (done) throw new ProofFailure(`${who} exited before printing ${prefix}`);
		buffered += value;
		let newline: number;
		while ((newline = buffered.indexOf("\n")) !== -1) {
			const line = buffered.slice(0, newline).trim();
			buffered = buffered.slice(newline + 1);
			if (line.length !== 0) progress(`  [${who}] ${line}`);
			if (line.startsWith(prefix)) {
				// Keep draining in the background so the child never blocks on a
				// full stdout pipe.
				void (async () => {
					try {
						while (!(await reader.read()).done) { /* drain */ }
					} catch { /* child ended */ }
				})();
				return line.slice(prefix.length).trim();
			}
		}
	}
}

/** Hold a child's stdout line by line as progress, and pass each line to `onLine`. */
async function pumpLines(
	child: Deno.ChildProcess,
	who: string,
	onLine: (line: string) => void = () => {},
): Promise<void> {
	const reader = child.stdout.pipeThrough(new TextDecoderStream()).getReader();
	let buffered = "";
	while (true) {
		const { value, done } = await reader.read();
		if (done) break;
		buffered += value;
		let newline: number;
		while ((newline = buffered.indexOf("\n")) !== -1) {
			const line = buffered.slice(0, newline).trim();
			buffered = buffered.slice(newline + 1);
			if (line.length === 0) continue;
			progress(`  [${who}] ${line}`);
			onLine(line);
		}
	}
}
