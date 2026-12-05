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
import { kill, parseHarnessArgs, ROOT } from "./relay_harness_common.ts";

const VARIABLE = "GLOWCAP_RELAY_IDLE_MS";
// Not digits only (text, a point), and one past the widest timer delay.
const REFUSED = ["abc", "1.5", "2147483648"];
const EXIT_CEILING_MS = 8000;

const inv = parseHarnessArgs(Deno.args);
const deadline = setTimeout(() => fail(`${inv.label} idle refusal scenario timed out after 30s`), 30_000);

for (const value of REFUSED) {
	const relay = new Deno.Command(inv.command[0], {
		args: inv.command.slice(1),
		cwd: ROOT,
		env: { ...inv.env, [VARIABLE]: value },
		stdout: "piped",
		stderr: "piped",
	}).spawn();
	const ended = relay.output();
	let timer: number | undefined;
	const outcome = await Promise.race([
		ended,
		new Promise<null>((resolve) => {
			timer = setTimeout(() => resolve(null), EXIT_CEILING_MS);
		}),
	]);
	clearTimeout(timer);
	if (outcome === null) {
		kill(relay);
		await ended.catch(() => {});
		fail(`the ${inv.label} relay kept running with ${VARIABLE}=${value} instead of refusing it at start`);
	}
	const stderr = new TextDecoder().decode(outcome.stderr);
	if (outcome.success) fail(`the ${inv.label} relay exited zero with ${VARIABLE}=${value}`);
	if (!stderr.includes(VARIABLE) || !stderr.includes(value)) {
		fail(
			`the ${inv.label} relay's refusal of ${VARIABLE}=${value} does not name the variable and the value: ${stderr}`,
		);
	}
	if (new TextDecoder().decode(outcome.stdout).includes(inv.marker)) {
		fail(`the ${inv.label} relay listened with ${VARIABLE}=${value}`);
	}
	console.log(`OK: the ${inv.label} relay refused ${VARIABLE}=${value} at start`);
}
clearTimeout(deadline);
Deno.exit(0);
