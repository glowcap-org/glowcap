// Shared external-listener proof: start one language binding, wait for its
// ephemeral TCP port, and let a real Spritely Goblins vat enliven and call the
// Host-wide actor it published. The language child must serve exactly one
// session and retire itself after the caller closes.
//
// Run: deno run -A interop/goblins_interop/binding_listen_harness.ts -- <listener argv...>

import { awaitMarker, progress, proofFail, runProofOrFail } from "../../bindings/proofs/_support/harness.ts";

const ROOT = new URL("../../", import.meta.url).pathname;
const LIB_DIR = new URL("../../zig-out/lib/", import.meta.url).pathname;
const ACTOR_SWISS = "glowcapActorSwissnumABCDEFGH1234";
const DIALER = "conformance/goblins-peer/racket/glowcap-actor-call.rkt";
const EXPECTED = 'DIAL OK: "Hello from a binding host: world"';
const installedArchiveEnv = {
	GLOWCAP_LIB_DIR: LIB_DIR,
	...(Deno.build.os === "darwin" ? { DYLD_LIBRARY_PATH: LIB_DIR } : { LD_LIBRARY_PATH: LIB_DIR }),
};

const sep = Deno.args.indexOf("--");
const listenerArgv = sep === -1 ? [...Deno.args] : Deno.args.slice(sep + 1);
if (listenerArgv.length === 0) proofFail("harness needs a listener argv after --");

const outcome = await runProofOrFail({
	// Covers the dial and the listener's close, from the listener's ready line.
	// It sits under the 30 seconds that stop the listener's executable, so the
	// harness reports first.
	deadlineMs: 27_000,
	timeoutMessage: () => "binding Goblins-listen proof timed out after 27s",
}, async (processes) => {
	// The listener may be `cargo run`, which waits on locks like a compile, so
	// no deadline runs until its executable prints the ready line. The target
	// runner's deadline bounds the executable meanwhile.
	processes.suspendDeadline();
	const listener = processes.spawn(listenerArgv[0], {
		args: listenerArgv.slice(1),
		cwd: ROOT,
		env: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const port = Number(await awaitMarker(listener, "GOBLINS-LISTENER-READY", "listener"));
	processes.armDeadline(27_000);
	if (!Number.isInteger(port) || port < 1 || port > 65535) {
		proofFail(`listener published an invalid port: ${port}`);
	}
	const dialer = processes.spawn("racket", {
		args: [DIALER, String(port), ACTOR_SWISS, "world", "0"],
		cwd: ROOT,
		env: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const [dialStatus, dialBytes] = await Promise.all([
		processes.status(dialer),
		new Response(dialer.stdout).bytes(),
	]);
	const dialOutput = new TextDecoder().decode(dialBytes).trim();
	if (dialOutput !== "") progress(`  [goblins] ${dialOutput}`);

	const listenerStatus = processes.status(listener);
	const listenerExited = await Promise.race([
		listenerStatus.then(() => true),
		new Promise<false>((resolve) => setTimeout(() => resolve(false), 5_000)),
	]);
	if (!listenerExited) await processes.stop(listener);
	return {
		dialCode: dialStatus.code,
		dialOutput,
		listenerCode: (await listenerStatus).code,
		listenerForcedClosed: !listenerExited,
	};
});

if (outcome.dialCode !== 0) proofFail(`Goblins dialer exited ${outcome.dialCode}`);
if (!outcome.dialOutput.includes(EXPECTED)) {
	proofFail(`Goblins read ${JSON.stringify(outcome.dialOutput)}, expected ${JSON.stringify(EXPECTED)}`);
}
if (outcome.listenerForcedClosed) proofFail("listener did not close itself after the served session");
if (outcome.listenerCode !== 0) proofFail(`listener exited ${outcome.listenerCode}`);
progress("PASS: Goblins dialed, enlivened, and called the binding-hosted actor");
Deno.exit(0);
