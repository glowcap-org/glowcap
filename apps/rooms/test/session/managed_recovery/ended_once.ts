// Every change the page lets go without its outcome ends once, through the
// session's effects, and a record forgotten while its work runs never takes a
// later change's record under the same id with it.
import { assertEquals } from "../../assert.ts";
import { refusalCode } from "../../support/browser_failure.ts";
import { fakeHandle, linkedWorkspace } from "../../support/managed_link.ts";
import { deferred, snapshot, viewer } from "../../support/managed_viewer.ts";
import { settle } from "../../support/wait.ts";
import type { RoomsManagedCommand } from "../../../../../zig-out/wasm/rooms/rooms_browser.js";
import type { ManagedRoomsSession } from "../../../web/ui/session/managed/session.ts";
import { type Ended, verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import type { SentWords } from "../../../web/ui/store/ended_changes.ts";
import { actVerdicts, type EndedSaid, openChanges } from "../../../web/ui/session/managed/open_changes.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { letGoReturns } from "../../../web/ui/session/managed/sent_words.ts";

/** A change the session answered `unknown`, whose status is `status`, asking
 * for `intent`. */
function uncertain(status: () => string, result?: () => Promise<unknown>, intent: unknown = null) {
	return fakeHandle<RoomsManagedCommand>({
		local: false,
		submit: () => Promise.resolve({ status: "unknown" }),
		status: () => Promise.resolve(status()),
		originalIntent: () => intent,
		...(result == null ? {} : { result, adopted: () => Promise.resolve(false) }),
		release: () => Promise.resolve("released"),
		free() {},
	});
}

/** Each change `session` ends, with the words of a send that never went out. */
function hear(session: ManagedRoomsSession): [string, Ended["verdict"], SentWords?][] {
	const heard: [string, Ended["verdict"], SentWords?][] = [];
	session.effects.onEnded((id, ended) =>
		heard.push(
			ended.verdict === "not-sent" && ended.words != null
				? [id, ended.verdict, ended.words]
				: [id, ended.verdict],
		)
	);
	return heard;
}

/** A send of `words kept` in the conversation `garden`. */
const say = ["held", 1, "say", ["garden", "words kept"]];
const kept: SentWords = { conversation: "garden", text: "words kept" };

for (
	const [status, verdict] of [
		["failed", "receipt-lost"],
		["unsent", "not-sent"],
		["committed", "result-expired"],
	] as const
) {
	Deno.test(`letting go a change the session calls ${status} ends it as ${verdict}`, async () => {
		const session = viewer({
			snapshot: () => Promise.resolve(snapshot()),
			recoverEffect: () =>
				Promise.resolve({
					status: () => Promise.resolve(status),
					originalIntent: () => say,
					release: () => Promise.resolve("released"),
					free() {},
				}),
		});
		await session.perform("abandoned", () => Promise.resolve(uncertain(() => "failed", undefined, say)))
			.catch(() => {});
		const heard = hear(session);
		const [row] = openChanges(session, [{ operation: "abandoned", status, resumable: false, released: false }]);
		await session.releaseOperation("abandoned");
		assertEquals([row.ending, heard, session.pending], [
			verdict,
			[["abandoned", verdict, ...(status === "unsent" ? [kept] : [])]],
			[],
		]);
		await session.close();
	});
}

Deno.test("letting go a change whose status the session cannot read ends it as maybe sent, and releases it", async () => {
	let released = 0;
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		recoverEffect: () =>
			Promise.resolve({
				status: () => Promise.reject(new Error("the status read failed")),
				originalIntent: () => say,
				release: () => {
					released++;
					return Promise.resolve("released");
				},
				free() {},
			}),
	});
	await session.perform("unread", () => Promise.resolve(uncertain(() => "failed", undefined, say))).catch(() => {});
	const heard = hear(session);
	openChanges(session, [{ operation: "unread", status: "unknown", resumable: false, released: false }]);
	await session.releaseOperation("unread");
	assertEquals([heard, released, session.pending], [[["unread", "receipt-lost"]], 1, []]);
	await session.close();
});

Deno.test("letting go an unsent send after a reload gives its words back and names it on the card", async () => {
	// The reloaded page lists the receipt but holds no request for it, so the
	// words come from the receipt the session keeps.
	const { workspace } = linkedWorkspace("reloaded", [], {
		effects: () =>
			Promise.resolve([{ operation: "reloaded", status: "unsent", resumable: false, released: false }]),
		recoverEffect: () =>
			Promise.resolve({
				status: () => Promise.resolve("unsent"),
				originalIntent: () => say,
				release: () => Promise.resolve("released"),
				free() {},
			}),
	});
	const session = viewer(workspace);
	await session.start();
	assertEquals([...session.effects.unsent.entries()], [["reloaded", say]], "the card names it by what it asked");
	const heard = hear(session);
	const said: [string, EndedSaid][] = [];
	const card = actVerdicts(session.effects, (id, ended) => said.push([id, ended]));
	const rows = openChanges(session, [{ operation: "reloaded", status: "unsent", resumable: false, released: false }]);
	card.show(rows.map((row) => [row.id, "A change"]), (words) => `Sending “${words.text}”`);
	await card.run("reloaded", "A change", () => session.releaseOperation("reloaded").then(() => {}));
	assertEquals([rows.map((row) => [row.id, row.letGo, row.ending]), heard, said, session.pending], [
		[["reloaded", true, "not-sent"]],
		[["reloaded", "not-sent", kept]],
		[["reloaded", { words: `Sending “words kept”: ${refusalText(verdictRefusal("not-sent"))}`, committed: false }]],
		[],
	]);
	assertEquals([...session.effects.unsent.entries()], [], "an ended change is named no longer");
	card.stop();
	await session.close();
});

const reply = "c".repeat(32);
for (
	const [kind, intent, words] of [
		["post of files", {
			upload: "post",
			operation: "reloaded",
			base: 1,
			conversation: "garden",
			caption: "a caption",
		}, {
			conversation: "garden",
			text: "a caption",
		}],
		["thread reply", ["reloaded", 1, "say", ["garden", "a reply", "[]", "", "", `in:${reply}`]], {
			conversation: "garden",
			text: "a reply",
			place: { kind: "in", word: reply },
		}],
		["act", ["reloaded", 1, "say", ["garden", "", "[]", "", "an act", `in:${reply}`]], undefined],
	] as const
) {
	Deno.test(`letting go an unsent ${kind} after a reload gives back what the card promised`, async () => {
		let recovered = 0;
		const { workspace } = linkedWorkspace("reloaded", [], {
			effects: () =>
				Promise.resolve([{ operation: "reloaded", status: "unsent", resumable: false, released: false }]),
			recoverEffect: () => {
				recovered++;
				return Promise.resolve({
					status: () => Promise.resolve("unsent"),
					originalIntent: () => intent,
					release: () => Promise.resolve("released"),
					free() {},
				});
			},
		});
		const session = viewer(workspace);
		await session.start();
		await session.effects.restore();
		assertEquals(recovered, 1, "a second pass asks for the unsent receipt no more");
		const heard = hear(session);
		const [row] = openChanges(session, [{
			operation: "reloaded",
			status: "unsent",
			resumable: false,
			released: false,
		}]);
		const [[, asked]] = [...session.effects.unsent.entries()];
		const promised = letGoReturns(row.ending, asked);
		await session.releaseOperation("reloaded");
		assertEquals([promised, heard], [
			words == null ? null : { words: true, files: false },
			[["reloaded", "not-sent", ...(words == null ? [] : [words])]],
		]);
		await session.close();
	});
}

Deno.test("finishing a held send the session calls unsent ends it as never sent, with its words", async () => {
	let status = "failed";
	const session = viewer({ snapshot: () => Promise.resolve(snapshot()) });
	await session.perform("held", () => Promise.resolve(uncertain(() => status, () => Promise.resolve(null), say)))
		.catch(() => {});
	const heard = hear(session);
	status = "unsent";
	const finished = await session.completeOperation("held").then(() => null, refusalCode);
	assertEquals([finished, heard, session.pending], ["local-not-sent", [["held", "not-sent", kept]], []]);
	await session.close();
});

Deno.test("a send the page ended as never sent stays ended after a reload", async () => {
	let released = false;
	const receipt = () =>
		fakeHandle<RoomsManagedCommand>({
			local: false,
			submit: () => Promise.resolve({ status: "unsent" }),
			status: () => Promise.resolve("unsent"),
			result: () => Promise.resolve({ observationFailure: "refused", knownAbsent: true }),
			originalIntent: () => say,
			release: () => {
				released = true;
				return Promise.resolve("released");
			},
			free() {},
		});
	const { workspace } = linkedWorkspace("reloaded", [], {
		effects: () => Promise.resolve([{ operation: "held", status: "unsent", resumable: false, released }]),
		recoverEffect: () => Promise.resolve(receipt()),
	});
	const before = viewer(workspace);
	await before.start();
	const heard = hear(before);
	await before.perform("held", () => Promise.resolve(receipt())).catch(() => {});
	await before.close();
	const after = viewer(workspace);
	await after.start();
	await after.effects.restore();
	assertEquals(
		[heard, [...after.effects.unsent.entries()], after.pending],
		[[["held", "not-sent", kept]], [], []],
		"the card offers no row for it, so letting go never fails its line twice",
	);
	await after.close();
});

Deno.test("letting go a change the page finished after it committed ends it as went through", async () => {
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		recoverEffect: () =>
			Promise.resolve({
				status: () => Promise.resolve("unknown"),
				originalIntent: () => null,
				release: () => Promise.resolve("released"),
				free() {},
			}),
	});
	const cancel = new AbortController();
	// Each completion takes the result in and then fails to show the line.
	const failed = await session.execute(
		"finished",
		() => session.perform("finished", () => Promise.resolve(uncertain(() => "committed"))),
		(operation) => {
			if (operation.finished !== true) session.effects.finish(operation);
			cancel.abort();
			throw new Error("the line could not be shown");
		},
		cancel.signal,
	).then(() => null, (error: unknown) => error);
	assertEquals(failed instanceof Error && failed.message, "the line could not be shown");
	const row = openChanges(session, []).find((change) => change.id === "finished");
	assertEquals(
		[row?.act, row?.letGo, row?.ending],
		["complete", true, "result-expired"],
		"the card offers it to finish or let go, and says letting go keeps it done",
	);
	const heard = hear(session);
	await session.releaseOperation("finished");
	assertEquals(heard, [["finished", "result-expired"]]);
	await session.close();
});

Deno.test("a held receipt whose result expired ends as went through", async () => {
	let status = "failed";
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		recoverEffect: () =>
			Promise.resolve({
				status: () => Promise.resolve("committed"),
				resume: () => Promise.resolve("committed"),
				free() {},
			}),
	});
	const expired = () =>
		Promise.reject(Object.assign(new Error("expired result"), { status: -12, reason: "LiveReferenceExpired" }));
	await session.perform("expired", () => Promise.resolve(uncertain(() => status, expired))).catch(() => {});
	const heard = hear(session);
	status = "committed";
	assertEquals(await session.completeOperation("expired"), true);
	assertEquals([heard, session.pending], [[["expired", "result-expired"]], []]);
	await session.close();
});

Deno.test("a completion asked after with no receipt anywhere ends once and frees its id", async () => {
	const session = viewer({
		snapshot: () => Promise.resolve(snapshot()),
		recoverEffect: () => Promise.resolve(undefined),
	});
	const heard = hear(session);
	const preparing = deferred<never>();
	const first = session.execute("waiting", () => preparing.promise, () => Promise.resolve()).catch(() => {});
	const asked = await session.effects.resume("waiting").then(() => null, (error: unknown) => refusalCode(error));
	assertEquals([asked, heard], ["local-receipt-lost", [["waiting", "receipt-lost"]]]);
	const next = await session.execute("waiting", () => Promise.reject(new Error("prepared later")), () => {
		throw new Error("never completes");
	}).then(() => null, (error: unknown) => error instanceof Error ? error.message : error);
	assertEquals(next, "prepared later", "a later change under the id is admitted");
	preparing.reject(new Error("the first preparation ends"));
	await first;
	await session.close();
});

Deno.test("work whose record was forgotten never forgets the record a later change took under its id", async () => {
	const reading = { gate: null as null | PromiseWithResolvers<void>, waiting: deferred<void>() };
	const session = viewer({
		snapshot: async () => {
			const gate = reading.gate;
			if (gate != null) {
				reading.gate = null;
				reading.waiting.resolve();
				await gate.promise;
			}
			return snapshot();
		},
		recoverEffect: () => Promise.resolve(undefined),
	});
	await session.perform("reused", () => Promise.resolve(uncertain(() => "failed"))).catch(() => {});
	assertEquals(session.pending, ["reused"]);
	const gate = deferred<void>();
	reading.gate = gate;
	// The page learns the receipt left and forgets its record, then reads the
	// session before its work ends.
	const asked = session.completeOperation("reused").then(() => null, (error: unknown) => refusalCode(error));
	await reading.waiting.promise;
	await session.perform("reused", () => Promise.resolve(uncertain(() => "failed"))).catch(() => {});
	assertEquals(session.pending, ["reused"], "a later change takes the id");
	gate.resolve();
	assertEquals(await asked, "local-receipt-lost");
	await settle();
	assertEquals(session.pending, ["reused"], "the earlier work leaves the later change's record");
	await session.close();
});
