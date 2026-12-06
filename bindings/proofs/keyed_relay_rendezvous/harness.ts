// The shared stand for the keyed-relay rendezvous proof family (ADR-0034):
// start the reference relay (`bindings/ts/relay/serve.ts`, which owns the
// `/register` and `?rendezvous=` legs), start the registered non-listening
// peer, then run one binding's client with its complete hinted locator appended
// to argv. Each client configures an unusable local fallback, so success proves
// the target's advertised relay route selected the bridge.
//
// Run: deno run -A bindings/proofs/keyed_relay_rendezvous/harness.ts [--wss] -- <client argv...>

import { RELAY_READY_MARKER } from "@glowcap/relay";
import { awaitMarker, progress, proofFail, pumpLines, runProofOrFail } from "../_support/harness.ts";

const ROOT = new URL("../../../", import.meta.url).pathname;
const TLS_CERT = new URL("../../../test/net/fixtures/tls_server.pem", import.meta.url).pathname;
const TLS_KEY = new URL("../../../test/net/fixtures/tls_server.key", import.meta.url).pathname;
const TLS_ROOT = new URL("../../../test/net/fixtures/tls_root.pem", import.meta.url).pathname;
const LIB_DIR = new URL("../../../zig-out/lib/", import.meta.url).pathname;
const installedArchiveEnv = {
	GLOWCAP_LIB_DIR: LIB_DIR,
	...(Deno.build.os === "darwin" ? { DYLD_LIBRARY_PATH: LIB_DIR } : { LD_LIBRARY_PATH: LIB_DIR }),
};

const sep = Deno.args.indexOf("--");
const harnessArgs = sep === -1 ? [...Deno.args] : Deno.args.slice(0, sep);
if (harnessArgs.some((arg) => arg !== "--wss")) {
	proofFail(`unknown harness option: ${harnessArgs.find((arg) => arg !== "--wss")}`);
}
const overWss = harnessArgs.includes("--wss");
const clientArgv = sep === -1 ? [...Deno.args] : Deno.args.slice(sep + 1);
if (clientArgv.length === 0) proofFail("harness needs a client argv after --");

const clientCode = await runProofOrFail({
	// Covers the relay and the registered peer. It sits under the 30 seconds
	// that stop a non-Cargo client's row, so the harness reports first.
	deadlineMs: 27_000,
	timeoutMessage: () => "keyed-relay rendezvous proof timed out after 27s",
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
		env: overWss
			? {
				...installedArchiveEnv,
				GLOWCAP_RELAY_TLS_CERT: TLS_CERT,
				GLOWCAP_RELAY_TLS_KEY: TLS_KEY,
			}
			: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const relayPort = await awaitMarker(relay, RELAY_READY_MARKER, "relay");
	const relayUrl = `${overWss ? "wss" : "ws"}://localhost:${relayPort}/relay`;

	const peer = processes.spawn("deno", {
		args: [
			"run",
			...(overWss ? ["--unsafely-ignore-certificate-errors=localhost"] : []),
			"--allow-net",
			"--allow-ffi",
			"--allow-env",
			"--allow-read",
			"bindings/proofs/keyed_relay_rendezvous/registered_peer.ts",
			relayUrl,
		],
		cwd: ROOT,
		env: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const locator = await awaitMarker(peer, "REGISTERED-PEER-READY", "peer");

	// The client may be `cargo run`, which waits on locks like a compile. Its
	// executable's own deadline (the target runner's) bounds what follows, and a
	// row that runs another client is bounded by its build step.
	processes.suspendDeadline();
	const client = processes.spawn(clientArgv[0], {
		args: [...clientArgv.slice(1), locator],
		cwd: ROOT,
		env: overWss
			? {
				...installedArchiveEnv,
				GLOWCAP_PROOF_WSS_RELAY_URL: relayUrl,
				GLOWCAP_PROOF_WSS_RELAY_CA_FILE: TLS_ROOT,
			}
			: installedArchiveEnv,
		stdout: "piped",
		stderr: "inherit",
	});
	const [status] = await Promise.all([processes.status(client), pumpLines(client, "client")]);
	return status.code;
});
if (clientCode !== 0) proofFail(`client exited ${clientCode}`);
progress("PASS: harness relayed a green client run");
Deno.exit(0);
