// The shared stand for the noise-relay managed-listen proof family: start the
// reference relay (`bindings/ts/relay/serve.ts`, which owns the `/register`
// and `?rendezvous=` legs), run one binding's *listener* with the relay and
// registration URLs appended to argv, wait for its advertised locator, then
// dial that locator with the known-good Deno client and require the greeting.
// Success proves the binding's managed listen helper registered the durable
// key, held the registration open, and served an accepted Noise_XK-sealed
// session end to end.
//
// Run: deno run -A bindings/proofs/noise_relay_listen/harness.ts -- <listener argv...>

import { RELAY_READY_MARKER } from "@glowcap/relay";
import { awaitMarker, progress, proofFail, pumpLines, runProofOrFail } from "../_support/harness.ts";

const ROOT = new URL("../../../", import.meta.url).pathname;
const LIB_DIR = new URL("../../../zig-out/lib/", import.meta.url).pathname;
const installedArchiveEnv = {
	GLOWCAP_LIB_DIR: LIB_DIR,
	...(Deno.build.os === "darwin" ? { DYLD_LIBRARY_PATH: LIB_DIR } : { LD_LIBRARY_PATH: LIB_DIR }),
};

const sep = Deno.args.indexOf("--");
const listenerArgv = sep === -1 ? [...Deno.args] : Deno.args.slice(sep + 1);
if (listenerArgv.length === 0) proofFail("harness needs a listener argv after --");

const outcome = await runProofOrFail({
	// Covers the relay, then what follows the listener's ready line. It sits
	// under the 30 seconds that stop the listener's executable, so the harness
	// reports first.
	deadlineMs: 27_000,
	timeoutMessage: () => "noise-relay listen proof timed out after 27s",
}, async (processes) => {
	const relay = processes.spawn("deno", {
		args: [
			"run",
			"--allow-net",
			"--allow-ffi",
			"--allow-env",
			"--allow-read",
			"bindings/ts/relay/serve.ts",
			"0",
		],
		cwd: ROOT,
		env: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const relayPort = await awaitMarker(relay, RELAY_READY_MARKER, "relay");
	const relayUrl = `ws://localhost:${relayPort}/relay`;
	const registerUrl = `ws://localhost:${relayPort}/register`;

	// The listener may be `cargo run`, which waits on locks like a compile, so no
	// deadline runs until its executable prints the ready line. The target
	// runner's deadline bounds the executable meanwhile.
	processes.suspendDeadline();
	const listener = processes.spawn(listenerArgv[0], {
		args: [...listenerArgv.slice(1), relayUrl, registerUrl],
		cwd: ROOT,
		env: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const locator = await awaitMarker(listener, "RELAY-LISTENER-READY", "listener");
	processes.armDeadline(27_000);

	const client = processes.spawn("deno", {
		args: [
			"run",
			"-A",
			"--unstable-ffi",
			"bindings/proofs/noise_relay_listen/dial_client.ts",
			locator,
		],
		cwd: ROOT,
		env: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const [clientStatus] = await Promise.all([processes.status(client), pumpLines(client, "dial client")]);
	const clientCode = clientStatus.code;

	const listenerStatus = processes.status(listener);
	const listenerExited = await Promise.race([
		listenerStatus.then(() => true),
		new Promise<false>((resolve) => setTimeout(() => resolve(false), 5_000)),
	]);
	if (!listenerExited) {
		await processes.stop(listener);
	}
	return {
		clientCode,
		listenerCode: (await listenerStatus).code,
		listenerForcedClosed: !listenerExited,
	};
});
if (outcome.clientCode !== 0) proofFail(`dial client exited ${outcome.clientCode}`);
if (outcome.listenerForcedClosed) proofFail("listener did not close itself after the served session");
if (outcome.listenerCode !== 0) proofFail(`listener exited ${outcome.listenerCode}`);
progress("PASS: the managed listener registered, advertised, and served a sealed session");
Deno.exit(0);
