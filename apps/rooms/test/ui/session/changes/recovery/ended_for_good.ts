// A held change the session answers for good, without a commit, ends on
// whatever shows it, so a line can offer what to do next.
import { assertEquals } from "../../../../support/assert.ts";
import { fakeHandle } from "../../../../support/attached_link.ts";
import { snapshot, viewer } from "../../../../support/viewer.ts";
import type {
	RoomsManagedCommand,
	RoomsManagedRecoveredEffect,
} from "../../../../../../../zig-out/wasm/rooms/rooms_browser.js";

for (const [answered, verdict] of [["unsent", "not-sent"], ["unknown", "receipt-lost"]] as const) {
	Deno.test(`a held change the session later answers is ${answered} for good ends what shows it`, async () => {
		let status = "failed";
		const session = viewer({
			snapshot: () => Promise.resolve(snapshot()),
			recoverEffect: () => Promise.resolve(recovered),
		});
		const request = fakeHandle<RoomsManagedCommand>({
			local: false,
			submit: () => Promise.resolve({ status: "unknown" }),
			status: () => Promise.resolve(status),
			result: () => Promise.resolve({ observationFailure: "the room was full" }),
			free() {},
		});
		const recovered = fakeHandle<RoomsManagedRecoveredEffect>({
			status: () => Promise.resolve(status),
			resume: () => Promise.reject(new Error("the original executor is unavailable")),
			result: () => Promise.resolve({ observationFailure: "the room was full" }),
			free() {},
		});
		await session.execute(
			"held",
			() => session.perform("held", () => Promise.resolve(request)),
			() => Promise.resolve(),
		).catch(() => {});
		assertEquals(session.pending, ["held"]);
		const heard: [string, string, string][] = [];
		session.effects.onEnded((id, verdict, refusal) => heard.push([id, verdict, String(refusal)]));
		status = answered;
		const ended = await session.completeOperation("held").then(() => null, (error: unknown) => error);
		assertEquals(heard, [["held", verdict, String(ended)]], "what shows it hears what its gesture is told");
		assertEquals([session.pending, session.effects.resources.effects], [[], 0]);
		await session.close();
	});
}
