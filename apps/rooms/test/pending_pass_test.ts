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

Deno.test("the pending pass lifecycle uses the scheduler's cancellation", () => {
	const clock = manual();
	const pass = new PendingPass(clock.arm);
	const ran: string[] = [];
	pass.start(() => ran.push("first"));
	pass.start(() => ran.push("second"));
	clock.fire();
	assert(ran.join() === "second", `ran ${ran.join()}`);
	clock.fire();
	pass.cancel();
	pass.start(() => ran.push("cancelled"));
	pass.cancel();
	clock.fire();
	assert(ran.join() === "second", `ran ${ran.join()}`);
});
