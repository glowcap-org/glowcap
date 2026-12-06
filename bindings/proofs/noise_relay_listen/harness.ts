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
import { awaitMarker, ProofFailure, runProofOrFail } from "../_support/harness.ts";

const ROOT = new URL("../../../", import.meta.url).pathname;
const LIB_DIR = new URL("../../../zig-out/lib/", import.meta.url).pathname;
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
	timeoutMessage: () => "noise-relay listen proof timed out after 27s",
}, async (processes) => {
	if (listenerArgv.length === 0) throw new ProofFailure("harness needs a listener argv after --");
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

	const listener = processes.start(listenerArgv[0], {
		args: [...listenerArgv.slice(1), relayUrl, registerUrl],
		cwd: ROOT,
		env: installedArchiveEnv,
		stderr: "inherit",
	}, { who: "listener", readyPrefix: "RELAY-LISTENER-READY" });
	const locator = await listener.ready();

	const client = processes.start("deno", {
		args: [
			"run",
			"-A",
			"--unstable-ffi",
			"bindings/proofs/noise_relay_listen/dial_client.ts",
			locator,
		],
		cwd: ROOT,
		env: installedArchiveEnv,
		stderr: "inherit",
	}, { who: "dial client" });
	const [clientStatus] = await Promise.all([processes.status(client.child), client.lines]);
	const clientCode = clientStatus.code;

	const listenerStatus = processes.status(listener.child);
	const listenerExited = await Promise.race([
		listenerStatus.then(() => true),
		new Promise<false>((resolve) => setTimeout(() => resolve(false), 5_000)),
	]);
	if (!listenerExited) await processes.stop(listener.child);
	const listenerCode = (await listenerStatus).code;
	if (clientCode !== 0) throw new ProofFailure(`dial client exited ${clientCode}`);
	if (!listenerExited) throw new ProofFailure("listener did not close itself after the served session");
	if (listenerCode !== 0) throw new ProofFailure(`listener exited ${listenerCode}`);
});
Deno.exit(0);
