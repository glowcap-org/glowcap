// Process-owner regression: a diagnostic deadline must unwind through cleanup,
// and cleanup must reap even a child that ignores SIGTERM. This was validated
// against the pre-owner harness: its timer called `Deno.exit`, leaving both the
// fixture peer and a hung client alive under pid 1.

import { awaitMarker, ProofFailure, ProofProcesses, ProofTimeout, runProof } from "./harness.ts";

function expect(condition: boolean, message: string): void {
	if (!condition) throw new Error(message);
}

Deno.test("a proof deadline reaps a SIGTERM-resistant child before it reports", async () => {
	let victimPid = 0;
	let victimPort = 0;
	let failure: unknown = null;
	try {
		await runProof({
			deadlineMs: 1_500,
			killGraceMs: 100,
			timeoutMessage: () => `injected deadline after child ${victimPid} started`,
		}, async (processes) => {
			const victim = processes.spawn(Deno.execPath(), {
				args: [
					"eval",
					'const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 }); Deno.addSignalListener("SIGTERM", () => {}); console.log(`READY ${Deno.pid} ${(listener.addr as Deno.NetAddr).port}`); setInterval(() => {}, 1_000);',
				],
				stdout: "piped",
				stderr: "inherit",
			});
			const marker = await awaitMarker(victim, "READY", "resistant child");
			const [pidText, portText] = marker.split(/\s+/);
			victimPid = Number(pidText);
			victimPort = Number(portText);
			await new Promise<never>(() => {});
		});
	} catch (raised) {
		failure = raised;
	}

	expect(victimPid > 0, "the injected child never reached its ready marker");
	expect(victimPort > 0, "the injected child did not report its held port");
	expect(failure instanceof ProofTimeout, `deadline reported as ${failure}`);
	expect(
		String(failure).includes(`child ${victimPid} started`),
		`deadline lost its live diagnostic: ${failure}`,
	);

	let survived = false;
	let probe: Deno.TcpListener | undefined;
	try {
		// Prove cleanup through release of an operating-system resource rather
		// than signalling a PID that the kernel may already have reused.
		probe = Deno.listen({ hostname: "127.0.0.1", port: victimPort });
	} catch (raised) {
		if (raised instanceof Deno.errors.AddrInUse) survived = true;
		else throw raised;
	} finally {
		probe?.close();
	}
	if (survived) {
		// Keep a red regression run from becoming the process leak it detects.
		try {
			Deno.kill(victimPid, "SIGKILL");
		} catch (raised) {
			if (!(raised instanceof Deno.errors.NotFound)) throw raised;
		}
	}
	expect(
		!survived,
		`child ${victimPid} survived the proof owner's cleanup on port ${victimPort}`,
	);
});

const VICTIM =
	'const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 }); Deno.addSignalListener("SIGTERM", () => {}); console.log(`READY ${Deno.pid} ${(listener.addr as Deno.NetAddr).port}`); setInterval(() => {}, 1_000);';

/** Whether something still listens on `port`, probed through the operating system. */
function portHeld(port: number): boolean {
	try {
		Deno.listen({ hostname: "127.0.0.1", port }).close();
		return false;
	} catch (raised) {
		if (raised instanceof Deno.errors.AddrInUse) return true;
		throw raised;
	}
}

async function spawnVictim(processes: ProofProcesses): Promise<{ pid: number; port: number }> {
	const victim = processes.spawn(Deno.execPath(), {
		args: ["eval", VICTIM],
		stdout: "piped",
		stderr: "inherit",
	});
	const [pid, port] = (await awaitMarker(victim, "READY", "victim")).split(/\s+/).map(Number);
	return { pid, port };
}

async function expectFailure(run: () => Promise<unknown>): Promise<unknown> {
	try {
		await run();
	} catch (raised) {
		return raised;
	}
	throw new Error("the proof did not fail");
}

/** An executable named `cargo` whose body is the shell text given. */
async function fakeCargo(body: string): Promise<string> {
	const directory = await Deno.makeTempDir();
	const path = `${directory}/cargo`;
	await Deno.writeTextFile(path, `#!/bin/sh\n${body}\n`);
	await Deno.chmod(path, 0o755);
	return path;
}

const options = { deadlineMs: 200, killGraceMs: 100, timeoutMessage: () => "deadline" };

Deno.test("a cargo child that prints nothing leaves the deadline suspended", async () => {
	const cargo = await fakeCargo("sleep 2");
	let waited = false;
	await runProof(options, async (processes) => {
		processes.start(cargo, {}, { who: "cargo" });
		await new Promise((resolve) => setTimeout(resolve, 600));
		waited = true;
	});
	expect(waited, "the deadline expired while a cargo start was in flight");
});

Deno.test("a cargo child's first line arms the deadline, which expires as ProofTimeout", async () => {
	const cargo = await fakeCargo("echo up; sleep 5");
	const failure = await expectFailure(() =>
		runProof(options, async (processes) => {
			const started = processes.start(cargo, {}, { who: "cargo" });
			expect(await started.ready() === "up", "the first line is the sign of life");
			await new Promise<never>(() => {});
		})
	);
	expect(failure instanceof ProofTimeout, `armed deadline reported as ${failure}`);
});

Deno.test("a child that is not cargo never suspends the deadline", async () => {
	const failure = await expectFailure(() =>
		runProof(options, async (processes) => {
			processes.start("sleep", { args: ["5"] }, { who: "sleep" });
			await new Promise<never>(() => {});
		})
	);
	expect(failure instanceof ProofTimeout, `deadline reported as ${failure}`);
});

Deno.test("a cargo child that exits before its sign of life fails the proof and re-arms the deadline", async () => {
	const cargo = await fakeCargo("exit 3");
	let reported = "";
	const failure = await expectFailure(() =>
		runProof(options, async (processes) => {
			const started = processes.start(cargo, {}, { who: "cargo", readyPrefix: "READY" });
			try {
				await started.ready();
			} catch (raised) {
				reported = String(raised);
			}
			await new Promise<never>(() => {});
		})
	);
	expect(reported.includes("cargo exited before printing READY"), `ready reported ${reported}`);
	expect(failure instanceof ProofTimeout, `the exit left the deadline suspended: ${failure}`);
});

Deno.test("a body that fails after spawning a child leaves no child alive", async () => {
	let victim = { pid: 0, port: 0 };
	const failure = await expectFailure(() =>
		runProof({ ...options, deadlineMs: 30_000 }, async (processes) => {
			victim = await spawnVictim(processes);
			throw new ProofFailure("injected failure");
		})
	);
	expect(failure instanceof ProofFailure && !(failure instanceof ProofTimeout), `reported ${failure}`);
	expect(victim.port > 0, "the victim never reached its ready marker");
	const survived = portHeld(victim.port);
	if (survived) Deno.kill(victim.pid, "SIGKILL");
	expect(!survived, `child ${victim.pid} survived a failed proof body`);
});

Deno.test("a SIGTERM joins every child, prints the held progress, and exits 143", async () => {
	const directory = await Deno.makeTempDir();
	const script = `${directory}/stopped.ts`;
	await Deno.writeTextFile(
		script,
		`import { awaitMarker, runProofOrFail } from ${JSON.stringify(new URL("./harness.ts", import.meta.url).href)};
await runProofOrFail({ deadlineMs: 60_000, timeoutMessage: () => "deadline" }, async (processes) => {
	const victim = processes.spawn(Deno.execPath(), { args: ["eval", ${
			JSON.stringify(VICTIM)
		}], stdout: "piped", stderr: "inherit" });
	console.error("MARK " + await awaitMarker(victim, "READY", "victim"));
	await new Promise<never>(() => {});
});
`,
	);
	const proof = new Deno.Command(Deno.execPath(), {
		args: ["run", "-A", script],
		stdout: "piped",
		stderr: "piped",
	}).spawn();
	const reader = proof.stderr.pipeThrough(new TextDecoderStream()).getReader();
	let errors = "";
	while (!errors.includes("MARK ")) {
		const { value, done } = await reader.read();
		if (done) throw new Error(`the stand ended early: ${errors}`);
		errors += value;
		if (errors.includes("MARK ") && !errors.endsWith("\n")) continue;
	}
	while (!errors.endsWith("\n")) errors += (await reader.read()).value ?? "";
	const [pid, port] = errors.split("MARK ")[1].trim().split(/\s+/).map(Number);
	proof.kill("SIGTERM");
	const [status, output] = await Promise.all([proof.status, new Response(proof.stdout).text()]);
	const survived = portHeld(port);
	if (survived) Deno.kill(pid, "SIGKILL");
	expect(status.code === 143, `the proof exited ${status.code}`);
	expect(output.includes("[victim] READY"), `held progress was lost: ${output}`);
	expect(!survived, `child ${pid} survived the proof's SIGTERM`);
});
