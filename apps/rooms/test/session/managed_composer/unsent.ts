// A line or command that did not go through after the reader typed on. The
// composer holds their newer words, so what was refused stays where it can be
// sent again, files and all.
import { assert, assertEquals } from "../../assert.ts";
import { reloadLosesWork } from "../../../web/ui/build_reload.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import { snapshot } from "../../support/managed_viewer.ts";
import { messageRefusedIn } from "../../../lib/text/conversation.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import {
	type ManagedOperation,
	ResultAcquisitionError,
	ResultExpired,
	TerminalObservationError,
} from "../../../web/ui/session/managed/operation.ts";
import type { RoomsManagedWorkspace } from "../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { keptFiles } from "../../../web/ui/session/managed/upload.ts";
import { fixture, store, tick } from "./fixture.ts";

export const settled = async () => {
	for (let i = 0; i < 5; i++) await tick();
};
export const plan = () => new File(["x"], "plan.txt", { type: "text/plain" });
export type Fixture = ReturnType<typeof fixture>;

/** A composer whose room takes files, and the uploads it asked for. */
export function posting() {
	const f = fixture();
	const room = store.getConv(f.page.projection, f.first.key);
	assert(room?.type === "room", "the fixture's room");
	store.put(f.page.projection, { ...room, grants: new Set(["files"]) });
	const current = snapshot();
	current.intent.conversations.push({
		kind: "room",
		id: "first",
		directory: "directory",
		name: "first",
		access: null,
		seat: "seat",
		control: null,
		reconnect: "manual",
		standing: null,
		draft: "",
	});
	Object.defineProperty(f.session, "current", { value: current });
	f.session.readNow = () => Promise.resolve(current);
	const uploads: { text: string; files: number; keep: number[] }[] = [];
	const answers: PromiseWithResolvers<void>[] = [];
	const workspace: Pick<RoomsManagedWorkspace, "prepareUpload"> = {
		prepareUpload: (_id, _revision, _conversation, text, _previews, sources, _line, keep) => {
			uploads.push({ text, files: sources.length, keep: [...keep] });
			for (const source of sources) source.free();
			const answer = Promise.withResolvers<void>();
			answers.push(answer);
			return Promise.resolve({ result: () => answer.promise });
		},
	};
	f.session.perform = async (_id, prepare) => {
		const prepared = await prepare(() => fakeHandle<RoomsManagedWorkspace>(workspace));
		return fakeHandle<ManagedOperation>({ result: () => prepared.result() });
	};
	return { f, uploads, answers };
}
export const lines = (f: Fixture) =>
	store.historyOf(f.page.projection, f.first.key).flatMap((item) => item.kind === "chat" ? [item] : []);
export const losesWork = (f: Fixture) => reloadLosesWork({ projection: f.page.projection, managedSession: null });

for (const unsure of ["terminal", "receipt lost", "result unread", "result expired"] as const) {
	for (const typed of [true, false]) {
		const then = typed ? "and the reader typed on" : "with an empty composer";
		Deno.test(`a send stopped by an unsure draft write (${unsure}) is not sent, ${then}`, async () => {
			const { f, uploads } = posting();
			const { projection } = f.page;
			const failure = {
				"terminal": new TerminalObservationError("gone"),
				"receipt lost": new LocalRefusal("receipt-lost"),
				"result unread": new ResultAcquisitionError(null, new Error("unread"), null),
				"result expired": new ResultExpired(),
			}[unsure];
			try {
				let writes = 0;
				f.session.drafts.flush = () => ++writes === 1 ? Promise.resolve() : Promise.reject(failure);
				f.actions.setDraft("first");
				f.actions.send();
				if (typed) f.actions.setDraft("typed since");
				await settled();
				assert(writes > 1, "the write ahead of the send ran");
				assertEquals([f.commands.length, uploads.length], [0, 0], "nothing was sent");
				const [line] = lines(f);
				assertEquals(line.state, "failed");
				assert(line.sendFailure?.includes("Nothing was sent") === true, "the line says why");
				if (typed) assertEquals(line.unsent?.submitted.text, "first");
				else assertEquals(store.activeDraft(projection).text, "first");
			} finally {
				f.close();
			}
		});
	}
}

Deno.test("a refusal met while the reader is elsewhere names the conversation, and a wait that outlives it is said", async () => {
	for (const gone of [false, true]) {
		const { f, answers } = posting();
		const { projection } = f.page;
		try {
			f.actions.setDraft("first");
			store.addDraftFiles(projection, [plan()]);
			f.actions.send();
			await settled();
			store.switchTo(projection, f.second.key);
			if (gone) store.forgetConv(projection, f.first.key);
			answers[0].reject(
				gone
					? new RoomsError("rate-limited", "retry-after-ms=60000; scope=message; owner=session")
					: new Error("the room refused it"),
			);
			await settled();
			const said = projection.get().toasts.map((notice) => notice.text);
			assertEquals(said.length, 1);
			if (gone) assertEquals(projection.get().actionRefusals.size, 0, "no wait is filed for a room that is gone");
			else {
				assertEquals(said, [messageRefusedIn("#first", refusalText(new Error("the room refused it")))]);
				assertEquals(lines(f)[0].sendFailure, refusalText(new Error("the room refused it")));
			}
		} finally {
			f.close();
		}
	}
});

for (const failed of ["the draft could not be kept", "the room refused it"] as const) {
	Deno.test(`a message with a file waits on its own line when ${failed} and the reader typed on`, async () => {
		const { f, uploads, answers } = posting();
		const { projection } = f.page;
		const saving = Promise.withResolvers<void>();
		if (failed === "the draft could not be kept") f.session.drafts.flush = () => saving.promise;
		try {
			f.actions.setDraft("first");
			store.addDraftFiles(projection, [plan()]);
			f.actions.send();
			await settled();
			f.actions.setDraft("typed since");
			if (failed === "the draft could not be kept") saving.reject(new Error("no room to save"));
			else answers[0].reject(new Error("refused"));
			await settled();
			const [line] = lines(f);
			assertEquals([line.state, line.text, line.unsent?.submitted.files.length], ["failed", "first", 1]);
			assertEquals(store.activeDraft(projection).text, "typed since");
			store.forgetConv(projection, f.second.key);
			f.actions.setDraft("");
			assert(losesWork(f), "a reload would drop it");

			f.session.drafts.flush = () => Promise.resolve();
			f.actions.retry(f.first.key, line.id);
			f.actions.retry(f.first.key, line.id);
			await settled();
			assertEquals(uploads.at(-1), { text: "first", files: 1, keep: [] });
			assertEquals(uploads.length, failed === "the room refused it" ? 2 : 1, "one press sends it once");
			assertEquals(lines(f).map((item) => item.state), ["sending"]);
			answers.at(-1)!.resolve();
			await settled();
			assertEquals(lines(f).map((item) => [item.state, item.unsent]), [[undefined, undefined]]);
			assertEquals(losesWork(f), false);
		} finally {
			f.close();
		}
	});
}

Deno.test("a line refused twice still waits, and discarding it takes it off", async () => {
	const { f, answers } = posting();
	try {
		f.actions.setDraft("first");
		store.addDraftFiles(f.page.projection, [plan()]);
		f.actions.send();
		await settled();
		f.actions.setDraft("typed since");
		answers[0].reject(new Error("refused"));
		await settled();
		f.actions.retry(f.first.key, lines(f)[0].id);
		await settled();
		answers[1].reject(new Error("refused again"));
		await settled();
		assertEquals([lines(f)[0].state, lines(f)[0].unsent != null], ["failed", true]);
		f.actions.withdraw(f.first.key, lines(f)[0].id);
		assertEquals(lines(f), []);
		assertEquals(store.activeDraft(f.page.projection).text, "typed since");
	} finally {
		f.close();
	}
});

Deno.test("a line that went back to the composer is not also kept on its line", async () => {
	const { f, answers } = posting();
	try {
		f.actions.setDraft("first");
		store.addDraftFiles(f.page.projection, [plan()]);
		f.actions.send();
		await settled();
		answers[0].reject(new Error("refused"));
		await settled();
		assertEquals([lines(f)[0].state, lines(f)[0].unsent], ["failed", undefined]);
		assertEquals(store.activeDraft(f.page.projection).files.length, 1);
	} finally {
		f.close();
	}
});

Deno.test("lines held to a wait each keep their words once the reader types on", async () => {
	const f = fixture();
	try {
		f.actions.setDraft("first");
		f.actions.send();
		await settled();
		f.actions.setDraft("second");
		f.actions.send();
		f.actions.setDraft("typed since");
		f.completion.reject(new RoomsError("rate-limited", "retry-after-ms=60000; scope=message; owner=session"));
		await settled();
		assertEquals(lines(f).map((item) => [item.text, item.unsent != null]), [["first", true], ["second", true]]);
		f.actions.retry(f.first.key, lines(f)[0].id);
		await settled();
		assertEquals(f.commands.length, 1, "the wait holds a retry too");
		assertEquals([lines(f)[0].state, lines(f)[0].unsent != null], ["failed", true]);
	} finally {
		f.close();
	}
});

Deno.test("a message waiting behind a send says so when its conversation closes first", async () => {
	const f = fixture();
	f.actions.setDraft("first");
	f.actions.send();
	await settled();
	f.actions.setDraft("second");
	f.actions.send();
	store.forgetConv(f.page.projection, f.first.key);
	f.completion.resolve();
	await settled();
	assertEquals(f.page.projection.get().toasts.length, 1);
	f.close();
});

Deno.test("a command refused before it starts can be recalled past words typed since", async () => {
	const f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
	const { projection } = f.page;
	const saving = Promise.withResolvers<void>();
	f.session.drafts.flush = () => saving.promise;
	try {
		f.actions.setDraft("/unignore ada");
		f.actions.send();
		f.actions.setDraft("typed since");
		saving.reject(new Error("no room to save"));
		await settled();
		assertEquals(store.activeDraft(projection).text, "typed since");
		assertEquals(projection.get().lastSent.get(f.first.key), "/unignore ada");
	} finally {
		f.close();
	}
});

Deno.test("whatever refuses a command is said where it was typed", async () => {
	const f = fixture({ unignore: () => Promise.reject(new RoomsError("no-such-room", "")), say: () => {} });
	const { projection } = f.page;
	try {
		f.actions.setDraft("/unignore ada");
		f.actions.send();
		await settled();
		assertEquals(projection.get().toasts.length, 0);
		assertEquals(store.historyOf(projection, f.first.key).filter((item) => item.kind === "sys").length, 1);
	} finally {
		f.close();
	}
});

const attached = (id: number, name: string) => ({ id, name, mime: "text/plain", size: 1 });

Deno.test("Enter twice on a file message's caption changes it once", async () => {
	const { f, uploads, answers } = posting();
	const { projection } = f.page;
	const files = [attached(1, "a.txt"), attached(2, "b.txt")];
	try {
		const line = store.chatItem(projection, "ada", "said earlier", true);
		store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true, attachments: files });
		store.startRefile(projection, line.id, "said earlier", files);
		f.actions.setDraft("said better");
		f.actions.send();
		f.actions.setDraft("said better");
		f.actions.send();
		await settled();
		// The room's copy names the files anew before the answer arrives.
		store.updateItem(projection, f.first.key, line.id, {
			attachments: [attached(3, "a.txt"), attached(4, "b.txt")],
		});
		answers[0].resolve();
		await settled();
		assertEquals(uploads, [{ text: "said better", files: 0, keep: [0, 1] }]);
		assertEquals(store.activeDraft(projection).changing, undefined);
	} finally {
		f.close();
	}
});

Deno.test("a change keeps the files the reader kept, or is refused", () => {
	const [a, b] = [attached(1, "a.txt"), attached(2, "b.txt")];
	const [a2, b2, c2] = [attached(3, "a.txt"), attached(4, "b.txt"), attached(5, "c.txt")];
	const added = new File(["x"], "c.txt", { type: "text/plain" });
	const kept = (keeping: typeof a[] | undefined, held: typeof a[], files: File[] = []) =>
		keptFiles({ keeping, files }, held);
	assertEquals(kept(undefined, [a, b]), [0, 1], "no choice keeps every file");
	assertEquals(kept([b], [a, b]), [1], "one the reader took off goes");
	assertEquals(kept([], [a, b]), []);
	assertEquals(kept([a, b], [a2, b2]), [0, 1], "named anew by the room");
	assertEquals(kept([a, b], [a2, b2, c2], [added]), [0, 1], "one being added replaces itself");
	assertEquals(kept([a, b], [a2, b2, c2]), null, "one the reader never saw");
	assertEquals(kept([a, b], [a2]), null, "one that is gone");
});

/** Send "first" with a file, then have the room refuse it with `error`. */
async function refused(error: Error, elsewhere: boolean, retried = false) {
	const { f, answers } = posting();
	const { projection } = f.page;
	f.actions.setDraft("first");
	store.addDraftFiles(projection, [plan()]);
	f.actions.send();
	await settled();
	if (retried) {
		f.actions.setDraft("typed since");
		answers[0].reject(new Error("the first refusal"));
		await settled();
		f.actions.retry(f.first.key, lines(f)[0].id);
		await settled();
	}
	if (elsewhere) store.switchTo(projection, f.second.key);
	answers.at(-1)!.reject(error);
	await settled();
	const said = projection.get().toasts.map((notice) => notice.text);
	const { sendFailure } = lines(f)[0];
	const waits = projection.get().actionRefusals.size;
	f.close();
	return { said, sendFailure, waits };
}
/** A fresh refusal each time, because what a line says of one is kept by it. */
const refusals = {
	plain: () => new Error("the room refused it"),
	timed: () => new RoomsError("rate-limited", "retry-after-ms=60000; scope=message; owner=session"),
	large: () => new RoomsError("request-too-large", ""),
};
for (const retried of [false, true]) {
	const press = retried ? "a retry" : "a send";
	for (const [kind, onLine, waits] of [["plain", true, 0], ["timed", false, 1], ["large", true, 1]] as const) {
		Deno.test(`${press} refused (${kind}) is explained where the reader is`, async () => {
			const why = refusalText(refusals[kind]());
			const here = await refused(refusals[kind](), false, retried);
			assertEquals([here.said, here.sendFailure, here.waits], [[], onLine ? why : undefined, waits]);
			const elsewhere = await refused(refusals[kind](), true, retried);
			assertEquals(elsewhere.said, [messageRefusedIn("#first", why)]);
		});
	}
}

for (const elsewhere of [false, true]) {
	Deno.test(`an edit refused with the reader ${elsewhere ? "elsewhere names its conversation" : "there is explained on its line"}`, async () => {
		const f = fixture();
		const { projection } = f.page;
		const answer = Promise.withResolvers<void>();
		const refusal = new Error("the room refused it");
		try {
			const line = store.chatItem(projection, "ada", "caption", true);
			store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true });
			store.startChange(projection, line.id, "new caption");
			f.executing(() => answer.promise);
			f.actions.send();
			await settled();
			if (elsewhere) store.switchTo(projection, f.second.key);
			answer.reject(refusal);
			await settled();
			const why = refusalText(refusal);
			const shown = lines(f)[0];
			assertEquals(shown.editFailure, why);
			assertEquals(
				projection.get().toasts.map((notice) => notice.text),
				elsewhere ? [messageRefusedIn("#first", why)] : [],
			);
		} finally {
			f.close();
		}
	});
}

Deno.test("leaving counts every draft, line and waiting message there, and a closing only what this page holds", () => {
	const f = fixture();
	const { projection } = f.page;
	const key = f.first.key;
	const drops = () => [store.leavingDrops(projection.get(), key), store.holdsUnsentIn(projection.get(), key)];
	const line = store.chatItem(projection, "ada", "caption", true);
	try {
		assertEquals(drops(), [false, false]);
		store.setDraft(projection, "typed", key);
		assertEquals(drops()[0], true, "a draft the session keeps goes with the conversation");
		store.startCommand(projection, "/topic ", key);
		assertEquals(drops()[0], true, "so does one set aside");
		store.resumeDraft(projection, key);
		store.setDraft(projection, "", key);
		store.setDraft(projection, "in a thread", store.draftKey(key, "word"));
		assertEquals(drops()[0], true, "so does a thread's");
		store.setDraft(projection, "", store.draftKey(key, "word"));
		store.deliver(projection, key, { ...line, lineId: 7, held: true });
		store.startChange(projection, line.id, "caption");
		assertEquals(drops(), [false, false], "words the page wrote are not the reader's");
		store.resumeDraft(projection, key);
		store.setSendWaiting(projection, key, true);
		assertEquals(drops(), [true, false], "a message waiting its turn is never sent");
	} finally {
		f.close();
	}
});
