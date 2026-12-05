// A scroll pass held for a conversation never runs once that conversation lets go of it.
import { PendingPass } from "../web/ui/panes/pending_pass.ts";
import { assert } from "./assert.ts";

/** A scheduler the test fires by hand, so no real time passes. */
function manual() {
	const queued: Array<{ run: () => void; live: boolean }> = [];
	return {
		arm: (run: () => void) => {
			const entry = { run, live: true };
			queued.push(entry);
			return () => {
				entry.live = false;
			};
		},
		fire: () => {
			for (const entry of queued) {
				if (!entry.live) continue;
				entry.live = false;
				entry.run();
			}
		},
	};
}

Deno.test("a pending pass that is cancelled never runs", () => {
	const clock = manual();
	const pass = new PendingPass(clock.arm);
	let ran = 0;
	pass.start(() => ran += 1);
	pass.cancel();
	clock.fire();
	assert(ran === 0, "a cancelled pass still ran");
});

Deno.test("a pending pass that is not cancelled runs once", () => {
	const clock = manual();
	const pass = new PendingPass(clock.arm);
	let ran = 0;
	pass.start(() => ran += 1);
	clock.fire();
	clock.fire();
	pass.cancel();
	assert(ran === 1, `the pass ran ${ran} times`);
});

Deno.test("starting a pass replaces the one pending", () => {
	const clock = manual();
	const pass = new PendingPass(clock.arm);
	const ran: string[] = [];
	pass.start(() => ran.push("first"));
	pass.start(() => ran.push("second"));
	clock.fire();
	assert(ran.join() === "second", `ran ${ran.join()}`);
});
