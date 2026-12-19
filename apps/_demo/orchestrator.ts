// Shared cross-language demo orchestrator.

export interface CliOptions {
	pinPort: number;
	attach: boolean;
}

export function parseCliArgs(args: string[]): CliOptions {
	let pinPort = 0;
	let attach = false;
	for (const a of args) {
		if (a === "--attach") attach = true;
		else if (a.startsWith("--port=")) {
			pinPort = Number(a.slice("--port=".length));
		} else {
			return { pinPort: -1, attach };
		}
	}
	return { pinPort, attach };
}

/** Split a demo's argv into its `--port=`/`--attach` options and everything
 * else (the positional Zig client/host path). The knowledge of which flags are
 * options lives here, once, beside `parseCliArgs`. */
export function splitDemoArgs(
	args: string[],
): { positional: string[]; options: CliOptions } {
	const positional: string[] = [];
	const optionArgs: string[] = [];
	for (const a of args) {
		if (a === "--attach" || a.startsWith("--port=")) optionArgs.push(a);
		else positional.push(a);
	}
	return { positional, options: parseCliArgs(optionArgs) };
}

/** The Deno permissions every demo server and client run under. */
export const DENO_FLAGS = ["run", "--allow-ffi", "--allow-read", "--allow-net"];

export function requireZigClientPath(
	positional: string[],
	usage: string,
): string {
	const zigClient = positional[0];
	if (!zigClient) {
		console.error(usage);
		Deno.exit(2);
	}
	return zigClient;
}

export function validatePortOptions(
	pinPort: number,
	attach: boolean,
	script: string,
): void {
	if (!Number.isInteger(pinPort) || pinPort < 0 || pinPort > 65535) {
		console.error(`${script}: --port must be an integer in 1..65535`);
		Deno.exit(2);
	}
	if (attach && pinPort === 0) {
		console.error(
			`${script}: --attach requires --port (there is no server to join without one)`,
		);
		Deno.exit(2);
	}
}

/** True if `cmd` can be spawned at all. */
export async function onPath(cmd: string): Promise<boolean> {
	try {
		await new Deno.Command(cmd, {
			args: ["--version"],
			stdout: "null",
			stderr: "null",
		}).output();
		return true;
	} catch {
		return false;
	}
}

export async function buildRust(
	root: string,
	manifest: string,
	features?: string[],
): Promise<boolean> {
	console.log(`demo: building the Rust client (cargo build)…`);
	const cargoArgs = ["build", "--manifest-path", `${root}/${manifest}`];
	if (features) cargoArgs.push("--features", features.join(","));
	const built = await new Deno.Command("cargo", {
		args: cargoArgs,
		cwd: root,
		stdout: "inherit",
		stderr: "inherit",
	}).output();
	if (!built.success) {
		throw new Error(`cargo is available but failed to build ${manifest}`);
	}
	return true;
}

/** The child's output ended before the line a reader waited for. */
export class OutputClosed extends Error {}

// Bound a malformed child's partial line and the output copied into a failure.
const MAX_ANNOUNCEMENT_LINE = 1024 * 1024;
const DIAGNOSTIC_TAIL = 4096;

/** Match one complete line. The caller keeps the reader on success and failure. */
export async function readUntil(
	reader: ReadableStreamDefaultReader<Uint8Array>,
	pattern: RegExp,
	miss: string,
	deadlineMs: number,
): Promise<RegExpMatchArray> {
	const decoder = new TextDecoder();
	const deadline = performance.now() + deadlineMs;
	let tail = "";
	const timeout = () => new Error(`${miss} within ${deadlineMs} ms\n${tail}`);
	async function scan(): Promise<RegExpMatchArray> {
		let pending = "";
		for (;;) {
			const next = await reader.read();
			// A continuously readable pipe can starve the timer.
			if (performance.now() >= deadline) throw timeout();
			if (next.done) throw new OutputClosed(`${miss}: its output closed\n${tail}`);
			const text = decoder.decode(next.value, { stream: true });
			tail = (tail + text).slice(-DIAGNOSTIC_TAIL);
			let start = 0;
			while (start < text.length) {
				const end = text.indexOf("\n", start);
				const part = text.slice(start, end < 0 ? text.length : end);
				if (pending.length + part.length > MAX_ANNOUNCEMENT_LINE) {
					throw new Error(`${miss}: announcement line too long`);
				}
				pending += part;
				if (end < 0) break;
				const match = pending.match(pattern);
				if (match) return match;
				pending = "";
				start = end + 1;
			}
		}
	}

	// Race the scan once so a chatty child cannot accumulate timer listeners.
	const expired = Promise.withResolvers<never>();
	const timer = setTimeout(() => expired.reject(timeout()), deadlineMs);
	try {
		return await Promise.race([scan(), expired.promise]);
	} finally {
		clearTimeout(timer);
	}
}

/** Read an announcement from one of a child's pipes, such as a listening port
 * and locator, then unlock the pipe for the caller to drain. */
export async function readAnnouncement(
	stream: ReadableStream<Uint8Array>,
	pattern: RegExp,
	miss: string,
	deadlineMs = 10_000,
): Promise<RegExpMatchArray> {
	const reader = stream.getReader();
	try {
		return await readUntil(reader, pattern, miss, deadlineMs);
	} finally {
		reader.releaseLock();
	}
}

/** Read an announcement on stderr, such as a listening port and locator. */
export async function readStderrAnnouncement(
	proc: Deno.ChildProcess,
	pattern: RegExp,
	miss: string,
): Promise<RegExpMatchArray> {
	return await readAnnouncement(proc.stderr, pattern, miss);
}

export function rejectAttach(
	attach: boolean,
	script: string,
	reason: string,
): void {
	if (attach) {
		console.error(`${script}: ${reason}`);
		Deno.exit(2);
	}
}

/** True when ``python3`` is on PATH and can ``import`` ``moduleImport``. */
export async function pythonCanImport(moduleImport: string): Promise<boolean> {
	if (!(await onPath("python3"))) return false;
	const check = await new Deno.Command("python3", {
		args: ["-c", `import ${moduleImport}`],
		stdout: "null",
		stderr: "null",
	}).output();
	return check.code === 0;
}

/** Run a child to completion and answer with its exit code and everything it
 * said on both pipes, stdout first. `env` is added to the environment this
 * process already has, so a caller names only what the child needs to be
 * told. With `echo`, each line is also printed as it arrives under that name,
 * so a run stopped at its deadline leaves what the child had said in the log. */
/** Run a child to its end and collect its output. With `echo`, each complete
 * line is printed as it arrives under that name, and with `onLine` it is also
 * handed to the caller, so a harness can sequence another child on what this
 * one has reached. */
export async function runChild(
	cmd: string,
	args: string[],
	root: string,
	options: { env?: Record<string, string>; echo?: string; onLine?: (line: string) => void } = {},
): Promise<{ code: number; out: string }> {
	const child = new Deno.Command(cmd, {
		args,
		stdout: "piped",
		stderr: "piped",
		cwd: root,
		env: options.env,
	}).spawn();
	const [stdout, stderr, status] = await Promise.all([
		readAll(child.stdout, options),
		readAll(child.stderr, options),
		child.status,
	]);
	return { code: status.code, out: stdout + stderr };
}

/** Read a pipe to its end. Each complete line, and the unterminated tail at the
 * end, is printed under `echo` when one is named and handed to `onLine`. */
async function readAll(
	stream: ReadableStream<Uint8Array>,
	{ echo, onLine }: { echo?: string; onLine?: (line: string) => void },
): Promise<string> {
	const decoder = new TextDecoder();
	let text = "";
	let pending = "";
	const arrived = (line: string) => {
		if (echo != null) console.log(`${echo}: ${line}`);
		onLine?.(line);
	};
	for await (const chunk of stream) {
		const piece = decoder.decode(chunk, { stream: true });
		text += piece;
		if (echo == null && onLine == null) continue;
		pending += piece;
		const lines = pending.split("\n");
		pending = lines.pop() ?? "";
		for (const line of lines) arrived(line);
	}
	const tail = decoder.decode();
	text += tail;
	if ((pending + tail).length > 0) arrived(pending + tail);
	return text;
}

export async function stopSpawnedServer(
	server: Deno.ChildProcess | null,
): Promise<void> {
	if (!server) return;
	try {
		server.kill("SIGTERM");
	} catch { /* already gone */ }
	await server.status;
}

/** One cross-language client: a name for the divider, the command to run, and
 * the argv to build once the server's announcement is read. `announced` holds
 * the announcement's captures after the port, such as the server's locator. */
export interface Participant {
	name: string;
	cmd: string;
	argv: (port: number, announced: string[]) => string[];
}

/** Everything a "one server, many-language clients over one OCapN session"
 * demo needs beyond the participants themselves. The `tasks` and `tools` demos
 * are the same orchestration spine with different nouns; it lives here so the
 * run loop — and the pass/fail accounting — has exactly one owner. */
export interface CrossLangDemo {
	/** The demo's name, used to prefix its log lines (e.g. "tasks"). */
	label: string;
	/** What the server is called in prose (e.g. "server", "coordinator"). */
	serverNoun: string;
	/** What a client is called in prose (e.g. "client", "agent"). */
	clientNoun: string;
	/** The server's command and its arguments for a pinned port (0 for any). */
	server: { cmd: string; args: (pinPort: number) => string[] };
	/** Matches the server's announcement on stdout. The first capture is the
	 * port, and any later captures reach each client's argv. */
	listenPattern: RegExp;
	/** For `--attach`: the captures after the port that the server already
	 * listening on `port` announced, read from where it recorded them. A demo
	 * without this refuses `--attach`. */
	attached?: (port: number) => Promise<string[]>;
	/** Runs after the server stops, to remove what it left behind. */
	cleanup?: () => Promise<void>;
	/** Reported if the server never announces its port. */
	listenMiss: string;
	/** The available clients plus a note on any that were skipped. */
	roster: () => Promise<{ participants: Participant[]; skipped: string[] }>;
	/** The success line, given a rendered language count ("3 languages"). */
	okLine: (langs: string) => string;
	/** The failure line, printed when any client exits non-zero. */
	failLine: string;
}

/** The captures an attached server announced, from the demo's record of them. */
async function attachedCaptures(demo: CrossLangDemo, port: number): Promise<string[]> {
	if (demo.attached == null) throw new Error(`${demo.label} demo cannot attach to a running ${demo.serverNoun}`);
	return await demo.attached(port);
}

/** Run a cross-language demo to completion and exit the process: spawn the
 * server (unless attaching), run every rostered client against it in turn,
 * print each client's output under a divider, and report one pass/fail summary.
 * There is one run loop, so a client's divider can only ever name that client. */
export async function runCrossLangDemo(
	demo: CrossLangDemo,
	pinPort: number,
	attach: boolean,
): Promise<never> {
	const root = Deno.cwd();
	const { participants, skipped } = await demo.roster();
	for (const s of skipped) console.log(`${demo.label} demo: skipping ${s}`);

	const server = attach ? null : new Deno.Command(demo.server.cmd, {
		args: demo.server.args(pinPort),
		stdout: "piped",
		stderr: "inherit",
		cwd: root,
	}).spawn();

	let failed = false;
	try {
		const announced = server ? await readAnnouncement(server.stdout, demo.listenPattern, demo.listenMiss) : null;
		const port = announced ? Number(announced[1]) : pinPort;
		const captures = announced ? announced.slice(2) : await attachedCaptures(demo, port);
		console.log(
			`${demo.label} demo: ${demo.serverNoun} on 127.0.0.1:${port}; running ${participants.length} ${demo.clientNoun}(s) (${
				participants.map((p) => p.name).join(", ")
			})\n`,
		);

		for (const p of participants) {
			const r = await runChild(p.cmd, p.argv(port, captures), root);
			console.log(`──────── ${p.name} (exit ${r.code}) ────────`);
			console.log(r.out.trimEnd());
			console.log("");
			if (r.code !== 0) failed = true;
		}

		if (failed) {
			console.error(demo.failLine);
		} else {
			const langs = participants.length === 1 ? "1 language" : `${participants.length} languages`;
			console.log(demo.okLine(langs));
			if (skipped.length > 0) console.log(`(skipped: ${skipped.join("; ")})`);
		}
	} finally {
		await stopSpawnedServer(server);
		await demo.cleanup?.();
	}

	Deno.exit(failed ? 1 : 0);
}
