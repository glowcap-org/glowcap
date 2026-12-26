// The relay contract's refusal of a bad idle timeout, parameterized over the
// relay program. `GLOWCAP_RELAY_IDLE_MS` is a whole number of milliseconds from
// 1 through the generated ceiling; anything else stops the relay at start,
// before it listens, naming the variable on stderr and exiting non-zero. A
// relay that fell back to the default or kept running with a timer that never
// fires would leave the bounded-resources clause off without a word.
//
// No browser peer, wasm, or session: each bad value starts the relay once and
// reads how it ends.

import { fail } from "../../test/assert.ts";
import { kill, parseHarnessArgs, RELAY_START_MS, ROOT } from "./relay_harness_common.ts";

const VARIABLE = "GLOWCAP_RELAY_IDLE_MS";
// Not digits only (text, a point, a sign), below the range, one past the widest
// timer delay, a digit string far past it, and 5000 nines, longer than Python's
// integer string limit. Each refusal names the variable. The idle proof's
// accepted case, 500 behind 4400 zeros, holds all four relays to the same
// digits-then-range rule.
const REFUSED = ["abc", "1.5", "0", "-5", "2147483648", "99999999999999999999999", "9".repeat(5000)];

const inv = parseHarnessArgs(Deno.args);

async function collect(stream: ReadableStream<Uint8Array>): Promise<string> {
	let text = "";
	const decoder = new TextDecoder();
	for await (const chunk of stream) text += decoder.decode(chunk, { stream: true });
	return text;
}

for (const value of REFUSED) {
	const relay = new Deno.Command(inv.command[0], {
		args: inv.command.slice(1),
		cwd: ROOT,
		env: { ...inv.env, [VARIABLE]: value },
		stdout: "piped",
		stderr: "piped",
	}).spawn();
	const stdout = collect(relay.stdout);
	const stderr = collect(relay.stderr);
	let timer: ReturnType<typeof setTimeout> | undefined;
	const status = await Promise.race([
		relay.status,
		new Promise<null>((resolve) => {
			timer = setTimeout(() => resolve(null), RELAY_START_MS);
		}),
	]);
	clearTimeout(timer);
	if (status === null) {
		kill(relay);
		await relay.status.catch(() => {});
		if ((await stdout).includes(inv.marker)) {
			fail(`the ${inv.label} relay kept running with ${VARIABLE}=${value} instead of refusing it at start`);
		}
		fail(
			`the ${inv.label} relay neither refused nor started within ${RELAY_START_MS}ms with ${VARIABLE}=${value}: ${await stderr}`,
		);
	}
	const [out, err] = [await stdout, await stderr];
	if (status.success) fail(`the ${inv.label} relay exited zero with ${VARIABLE}=${value}`);
	if (!err.includes(VARIABLE) || !err.includes(value)) {
		fail(
			`the ${inv.label} relay's refusal of ${VARIABLE}=${value} does not name the variable and the value: ${err}`,
		);
	}
	if (out.includes(inv.marker)) fail(`the ${inv.label} relay listened with ${VARIABLE}=${value}`);
	console.log(`OK: the ${inv.label} relay refused ${VARIABLE}=${value} at start`);
}
Deno.exit(0);
