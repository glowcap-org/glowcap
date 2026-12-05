// A browser proof's scenario deadline has one owner: the build step's wrapper
// seconds. The proof reads them and keeps thirty seconds below, so no proof
// names its own total.

import { scenarioSeconds } from "./support/deadline.ts";
import { assertEquals } from "./assert.ts";

Deno.test("the scenario keeps the wrapper's seconds less its margin", () => {
	assertEquals(scenarioSeconds("330"), 300);
	assertEquals(scenarioSeconds("80"), 50);
	assertEquals(scenarioSeconds("31"), 1);
});

Deno.test("a proof run without the build step is refused, naming the step", () => {
	for (const absent of [undefined, ""]) {
		let refusal = "";
		try {
			scenarioSeconds(absent);
		} catch (error) {
			refusal = String(error);
		}
		assertEquals(refusal.includes("zig build rooms-web-"), true, `the absence was accepted or unnamed: ${refusal}`);
	}
});

Deno.test("a wrapper the margin would swallow is refused, not clamped", () => {
	for (const bad of ["30", "0", "-5", "abc", "12.5"]) {
		let refusal = "";
		try {
			scenarioSeconds(bad);
		} catch (error) {
			refusal = String(error);
		}
		assertEquals(
			refusal.includes("GLOWCAP_PROOF_WRAPPER_SECONDS"),
			true,
			`${bad} was accepted or unnamed: ${refusal}`,
		);
	}
});

Deno.test("no proof passes a literal total to scenarioDeadline", async () => {
	const proofs = new URL("./proofs/", import.meta.url);
	let using = 0;
	for await (const entry of Deno.readDir(proofs)) {
		if (!entry.name.endsWith(".ts")) continue;
		const source = await Deno.readTextFile(new URL(entry.name, proofs));
		for (const call of source.matchAll(/scenarioDeadline\(([^)]*)\)/g)) {
			using += 1;
			assertEquals(/^"[^"]*"$/.test(call[1].trim()), true, `${entry.name} passes more than a name: ${call[0]}`);
		}
	}
	assertEquals(using > 0, true, "no proof uses scenarioDeadline, so this check read nothing");
});
