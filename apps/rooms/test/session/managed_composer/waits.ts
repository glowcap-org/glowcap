// What a wait holds, and what leaves the composer beside a command or an edit.
import { assert, assertEquals } from "../../assert.ts";
import { reloadLosesWork } from "../../../web/ui/store/build_reload.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import { heldRoom, snapshot, viewer } from "../../support/managed_viewer.ts";
import type { CommandPowers } from "../../../web/ui/commands/commands.ts";
import { fixture, limited, plan, posting, settled, store } from "./fixture.ts";
const { managedComposer } = await import("../../../web/ui/session/managed/lines/composer.ts");
const { editLine } = await import("../../../web/ui/session/managed/lines/edit.ts");
const { presentationFiles } = await import("../../../web/ui/session/managed/lines/files.ts");
const { ManagedProjection } = await import("../../../web/ui/session/managed/projection.ts");
const { RoomsPage } = await import("../../../web/ui/page.ts");

const said = (f: ReturnType<typeof fixture>) => f.commands.map(([verb]) => verb);

for (const queued of ["line", "edit"] as const) {
	Deno.test(`a ${queued} waiting behind a send that met a wait is held to it and kept`, async () => {
		using f = fixture();
		const { projection } = f.page;
		const line = store.chatItem(projection, "ada", "said earlier", true);
		store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true });
		f.submit("first");
		await settled();
		if (queued === "edit") store.startChange(projection, line.id, "said earlier");
		f.submit("second");
		assert(reloadLosesWork({ projection, managedSession: null }), "a reload would drop it");
		f.completion.reject(limited());
		await settled();
		assertEquals(said(f), ["say"], "only the first was asked");
		assertEquals(store.draftFor(projection).text, "second");
		assertEquals(projection.get().waitingSends.size, 0);
		assertEquals(projection.get().actionRefusals.size, 1);
	});
}

Deno.test("a command sent during a wait does not end it", async () => {
	let ran = 0;
	using f = fixture({ unignore: () => Promise.resolve(++ran > 0), say: () => {} });
	f.submit("first");
	f.completion.reject(limited());
	await settled();
	f.submit("/unignore ada");
	await settled();
	assertEquals(ran, 1);
	f.submit("again");
	await settled();
	assertEquals(said(f), ["say"]);
	assertEquals(store.draftFor(f.page.projection).text, "again");
});

Deno.test("a wait holds a line a command words, and a command nobody knows says so", async () => {
	using f = fixture();
	const { projection } = f.page;
	f.submit("first");
	f.completion.reject(limited());
	await settled();
	const said = () => store.historyOf(projection, f.first.key).filter((item) => item.kind === "sys").length;
	const before = said();
	f.submit("/me waves");
	await settled();
	assertEquals([store.draftFor(projection).text, said()], ["/me waves", before]);
	f.submit("/nosuch");
	await settled();
	assertEquals([store.draftFor(projection).text, said()], ["/nosuch", before + 1]);
	assertEquals(f.commands.length, 1, "nothing was asked during the wait");
});

for (const when of ["at once", "behind a send"] as const) {
	Deno.test(`a file picked beside a command sent ${when} stays for the next line`, async () => {
		using f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
		const { projection } = f.page;
		const file = new File(["x"], "plan.txt");
		const room = store.getConv(projection, f.first.key);
		assert(room?.type === "room", "the fixture's room");
		store.put(projection, { ...room, grants: new Set(["files"]) });
		if (when === "behind a send") {
			f.submit("first");
			await settled();
		}
		f.submit("/unignore ada", file);
		f.completion.resolve();
		await settled();
		assertEquals([store.draftFor(projection).text, store.draftFor(projection).files], ["", [file]]);
	});
}

const attached = { id: 1, name: "earlier.txt", mime: "text/plain", size: 1, width: 0, height: 0 };
for (const files of [[], [attached]]) {
	Deno.test(`a file added while changing a message holding ${files.length} is sent with the change`, async () => {
		const { f, uploads, onto, answers } = posting();
		using _ = f;
		const { projection } = f.page;
		const line = store.chatItem(projection, "ada", "said earlier", true);
		store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true, attachments: files });
		store.startChange(projection, line.id, "said earlier");
		f.submit("said better", plan());
		await settled();
		assertEquals([uploads, onto], [[{ text: "said better", files: 1, keep: files.map((_, i) => i) }], ["7"]]);
		assertEquals(said(f), [], "it went as one change");
		answers[0].resolve();
		await settled();
	});
}

for (const typed of [false, true]) {
	Deno.test(`an edit the session makes wait is said once${typed ? " by /edit" : ""}, and not on its line`, async () => {
		const page = new RoomsPage();
		const current = snapshot();
		current.intent.conversations.push(heldRoom({ seat: "seat" }));
		const failure = {
			status: -12,
			reason: "rate-limited",
			code: "rate-limited",
			detail: "retry-after-ms=60000; scope=message; owner=session",
			retryAfterMs: 60000,
			scope: "message",
			owner: "session",
		};
		let sent = 0;
		const session = viewer({
			snapshot: () => Promise.resolve(current),
			prepareCommand: () => {
				sent += 1;
				return Promise.resolve({
					submit: () => Promise.resolve({ status: "unsent" }),
					status: () => Promise.resolve("unsent"),
					result: () => Promise.resolve({ observationFailure: "rate-limited", knownAbsent: true, failure }),
					free() {},
				});
			},
		});
		await session.readNow();
		const { projection } = page;
		const shown = new ManagedProjection(
			page,
			session,
			presentationFiles(projection),
			() => {},
			() => {},
		);
		const stop = shown.bind();
		try {
			const row = [...projection.get().convs.values()].find((conv) => conv.type === "room");
			assert(row != null, "the held room is shown");
			store.setRoomMembership(projection, row.key, { state: "joined" });
			store.switchTo(projection, row.key);
			const line = store.chatItem(projection, "ada", "said earlier", true);
			store.deliver(projection, row.key, { ...line, lineId: 7, held: true });
			const editLast = (text: string) => editLine(page, session, row.key, line.id, text).then(() => null);
			const powers = fakeHandle<CommandPowers>({ you: () => "ada", standingHere: () => "", editLast });
			const composer = managedComposer(page, session, () => powers);
			if (!typed) store.startChange(projection, line.id, "said earlier");
			composer.setDraft(typed ? "/edit said better" : "said better");
			composer.send();
			const said = () =>
				projection.get().actionRefusals.size +
				store.historyOf(projection, row.key).filter((item) => item.kind === "sys").length;
			for (let turn = 0; said() === 0 && turn < 100; turn++) await new Promise((next) => setTimeout(next, 5));
			const item = store.historyOf(projection, row.key).find(({ id }) => id === line.id);
			assert(item?.kind === "chat", "the line stays");
			assertEquals([sent, said(), item.editFailure, item.pendingEdit], [1, 1, undefined, undefined]);
		} finally {
			stop();
			await session.close();
		}
	});
}
