// Shared external-listener proof: start one language binding, wait for its
// ephemeral TCP port, and let a real Spritely Goblins vat enliven and call the
// Host-wide actor it published. The language child must serve exactly one
// session and retire itself after the caller closes.
//
// Run: deno run -A interop/goblins_interop/binding_listen_harness.ts -- <listener argv...>

import { progress, ProofFailure, runProofOrFail } from "../../bindings/proofs/_support/harness.ts";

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

await runProofOrFail({
	// Covers the whole proof but a `cargo` listener's start. It sits under the 30
	// seconds that stop the listener's executable, so the harness reports first.
	deadlineMs: 27_000,
	timeoutMessage: () => "binding Goblins-listen proof timed out after 27s",
}, async (processes) => {
	if (listenerArgv.length === 0) throw new ProofFailure("harness needs a listener argv after --");
	const listener = processes.start(listenerArgv[0], {
		args: listenerArgv.slice(1),
		cwd: ROOT,
		env: installedArchiveEnv,
		stderr: "inherit",
	}, { who: "listener", readyPrefix: "GOBLINS-LISTENER-READY" });
	const port = Number(await listener.ready());
	if (!Number.isInteger(port) || port < 1 || port > 65535) {
		throw new ProofFailure(`listener published an invalid port: ${port}`);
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

	const listenerStatus = processes.status(listener.child);
	const listenerExited = await Promise.race([
		listenerStatus.then(() => true),
		new Promise<false>((resolve) => setTimeout(() => resolve(false), 5_000)),
	]);
	if (!listenerExited) await processes.stop(listener.child);
	const listenerCode = (await listenerStatus).code;
	if (dialStatus.code !== 0) throw new ProofFailure(`Goblins dialer exited ${dialStatus.code}`);
	if (!dialOutput.includes(EXPECTED)) {
		throw new ProofFailure(`Goblins read ${JSON.stringify(dialOutput)}, expected ${JSON.stringify(EXPECTED)}`);
	}
	if (!listenerExited) throw new ProofFailure("listener did not close itself after the served session");
	if (listenerCode !== 0) throw new ProofFailure(`listener exited ${listenerCode}`);
});
Deno.exit(0);
