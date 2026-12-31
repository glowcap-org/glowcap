// A line or command that did not go through after the reader typed on. The
// composer holds their newer words, so what was refused stays where it can be
// sent again, files and all.
import { assert, assertEquals } from "../../../../support/assert.ts";
import { RoomsError } from "../../../../../lib/error_codes.ts";
import { messageRefusedIn } from "../../../../../lib/text/conversation.ts";
import { LocalRefusal, refusalText } from "../../../../../lib/text/failure.ts";
import {
	ResultAcquisitionError,
	ResultExpired,
	TerminalObservationError,
} from "../../../../../web/ui/session/changes/operation.ts";
import type { CommandPowers } from "../../../../../web/ui/state/commands/types.ts";
import { discardable } from "../../../../../web/ui/state/chat/conversation.ts";
import { editLine } from "../../../../../web/ui/session/lines/edit.ts";
import { fakeHandle } from "../../../../support/attached_link.ts";
import { keptFiles } from "../../../../../web/ui/session/lines/upload.ts";
import { fixture, limited, lines, losesWork, plan, posting, settled, state } from "./fixture.ts";

for (const unsure of ["terminal", "receipt lost", "result unread", "result expired"] as const) {
	for (const typed of [true, false]) {
		const then = typed ? "and the reader typed on" : "with an empty composer";
		Deno.test(`a send stopped by an unsure draft write (${unsure}) is not sent, ${then}`, async () => {
			const { f, uploads } = posting();
			using _ = f;
			const { store } = f.tab;
			const failure = {
				"terminal": new TerminalObservationError("gone"),
				"receipt lost": new LocalRefusal("receipt-lost"),
				"result unread": new ResultAcquisitionError(null, new Error("unread"), null),
				"result expired": new ResultExpired(),
			}[unsure];
			let writes = 0;
			f.session.drafts.flush = () => ++writes === 1 ? Promise.resolve() : Promise.reject(failure);
			f.submit("first");
			if (typed) f.actions.setDraft("typed since");
			await settled();
			assert(writes > 1, "the write ahead of the send ran");
			assertEquals([f.commands.length, uploads.length], [0, 0], "nothing was sent");
			const [line] = lines(f);
			assertEquals(line.state, "failed");
			assert(line.sendFailure?.includes("Nothing was sent") === true, "the line says why");
			if (typed) assertEquals(line.unsent?.submitted.text, "first");
			else assertEquals(state.draftFor(store).text, "first");
		});
	}
}

Deno.test("a refused line whose words went back to the composer can be put away", async () => {
	using f = fixture();
	f.submit("first");
	f.completion.reject(new Error("the room refused it"));
	await settled();
	assertEquals(state.draftFor(f.tab.store, f.first.key).text, "first");
	const [line] = lines(f);
	assertEquals([line.state, line.unsent, discardable(line)], ["failed", undefined, true]);
	f.actions.withdraw(f.first.key, line.id);
	assertEquals(lines(f), []);
	assertEquals(state.draftFor(f.tab.store, f.first.key).text, "first", "the words stay");
});

for (
	const [kind, refusal] of [["refused", () => new Error("the room refused it")], ["told to wait", limited]] as const
) {
	Deno.test(`a message ${kind} behind the phone's list of rooms is said in a notice`, async () => {
		using f = fixture();
		const { store } = f.tab;
		f.submit("first");
		await settled();
		store.set({ mobile: true });
		state.showRail(store, true);
		const error = refusal();
		f.completion.reject(error);
		await settled();
		assertEquals(store.get().toasts.map((notice) => notice.text), [
			messageRefusedIn("#first", refusalText(error)),
		]);
	});
}

Deno.test("a refusal met while the reader is elsewhere names the conversation, and a wait that outlives it is said", async () => {
	for (const gone of [false, true]) {
		const { f, answers } = posting();
		using _ = f;
		const { store } = f.tab;
		f.submit("first", plan());
		await settled();
		state.switchTo(store, f.second.key);
		if (gone) state.forgetConv(store, f.first.key);
		answers[0].reject(
			gone ? limited() : new Error("the room refused it"),
		);
		await settled();
		const said = store.get().toasts.map((notice) => notice.text);
		assertEquals(said.length, 1);
		if (gone) assertEquals(store.get().actionRefusals.size, 0, "no wait is filed for a room that is gone");
		else {
			assertEquals(said, [messageRefusedIn("#first", refusalText(new Error("the room refused it")))]);
			assertEquals(lines(f)[0].sendFailure, refusalText(new Error("the room refused it")));
		}
	}
});

for (const failed of ["the draft could not be kept", "the room refused it"] as const) {
	Deno.test(`a message with a file waits on its own line when ${failed} and the reader typed on`, async () => {
		const { f, uploads, answers } = posting();
		using _ = f;
		const { store } = f.tab;
		const saving = Promise.withResolvers<void>();
		if (failed === "the draft could not be kept") f.session.drafts.flush = () => saving.promise;
		f.submit("first", plan());
		await settled();
		f.actions.setDraft("typed since");
		if (failed === "the draft could not be kept") saving.reject(new Error("no room to save"));
		else answers[0].reject(new Error("refused"));
		await settled();
		const [line] = lines(f);
		assertEquals([line.state, line.text, line.unsent?.submitted.files.length], ["failed", "first", 1]);
		assertEquals(state.draftFor(store).text, "typed since");
		state.forgetConv(store, f.second.key);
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
	});
}

Deno.test("a line refused twice still waits, and discarding it takes it off", async () => {
	const { f, answers } = posting();
	using _ = f;
	f.submit("first", plan());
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
	assertEquals(state.draftFor(f.tab.store).text, "typed since");
});

Deno.test("a line that went back to the composer is not also kept on its line", async () => {
	const { f, answers } = posting();
	using _ = f;
	f.submit("first", plan());
	await settled();
	answers[0].reject(new Error("refused"));
	await settled();
	assertEquals([lines(f)[0].state, lines(f)[0].unsent], ["failed", undefined]);
	assertEquals(state.draftFor(f.tab.store).files.length, 1);
});

Deno.test("lines held to a wait each keep their words once the reader types on", async () => {
	using f = fixture();
	f.submit("first");
	await settled();
	f.submit("second");
	f.actions.setDraft("typed since");
	f.completion.reject(limited());
	await settled();
	assertEquals(lines(f).map((item) => [item.text, item.unsent != null]), [["first", true], ["second", true]]);
	f.actions.retry(f.first.key, lines(f)[0].id);
	await settled();
	assertEquals(f.commands.length, 1, "the wait holds a retry too");
	assertEquals([lines(f)[0].state, lines(f)[0].unsent != null], ["failed", true]);
});

Deno.test("a message waiting behind a send says so when its conversation closes first", async () => {
	const f = fixture();
	f.submit("first");
	await settled();
	f.submit("second");
	state.forgetConv(f.tab.store, f.first.key);
	f.completion.resolve();
	await settled();
	assertEquals(f.tab.store.get().toasts.length, 1);
	f.close();
});

Deno.test("a command refused before it starts can be recalled past words typed since", async () => {
	using f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
	const { store } = f.tab;
	const saving = Promise.withResolvers<void>();
	f.session.drafts.flush = () => saving.promise;
	f.submit("/unignore ada");
	f.actions.setDraft("typed since");
	saving.reject(new Error("no room to save"));
	await settled();
	assertEquals(state.draftFor(store).text, "typed since");
	assertEquals(store.get().lastSent.get(f.first.key), "/unignore ada");
});

const attached = (id: number, name: string) => ({ id, name, mime: "text/plain", size: 1 });

Deno.test("Enter twice on a file message's caption changes it once", async () => {
	const { f, uploads, answers } = posting();
	using _ = f;
	const { store } = f.tab;
	const files = [attached(1, "a.txt"), attached(2, "b.txt")];
	const line = state.chatItem(store, "ada", "said earlier", true);
	state.deliver(store, f.first.key, { ...line, lineId: 7, held: true, attachments: files });
	state.startRefile(store, line.id, "said earlier", files);
	f.submit("said better");
	f.submit("said better");
	await settled();
	// The room's copy names the files anew before the answer arrives.
	state.updateItem(store, f.first.key, line.id, {
		attachments: [attached(3, "a.txt"), attached(4, "b.txt")],
	});
	answers[0].resolve();
	await settled();
	assertEquals(uploads, [{ text: "said better", files: 0, keep: [0, 1] }]);
	assertEquals(state.draftFor(store).changing, undefined);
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
	const { store } = f.tab;
	f.submit("first", plan());
	await settled();
	if (retried) {
		f.actions.setDraft("typed since");
		answers[0].reject(new Error("the first refusal"));
		await settled();
		f.actions.retry(f.first.key, lines(f)[0].id);
		await settled();
	}
	if (elsewhere) state.switchTo(store, f.second.key);
	answers.at(-1)!.reject(error);
	await settled();
	const said = store.get().toasts.map((notice) => notice.text);
	const { sendFailure } = lines(f)[0];
	const waits = store.get().actionRefusals.size;
	f.close();
	return { said, sendFailure, waits };
}
/** A fresh refusal each time, because what a line says of one is kept by it. */
const refusals = {
	plain: () => new Error("the room refused it"),
	timed: limited,
	large: () => new RoomsError("request-too-large", ""),
};
for (const retried of [false, true]) {
	const press = retried ? "a retry" : "a send";
	for (const [kind, onLine, waits] of [["plain", true, 0], ["timed", false, 1], ["large", true, 0]] as const) {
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
		using f = fixture();
		const { store } = f.tab;
		const answer = Promise.withResolvers<void>();
		const refusal = new Error("the room refused it");
		const line = state.chatItem(store, "ada", "caption", true);
		state.deliver(store, f.first.key, { ...line, lineId: 7, held: true });
		state.startChange(store, line.id, "new caption");
		f.executing(() => answer.promise);
		f.actions.send();
		await settled();
		if (elsewhere) state.switchTo(store, f.second.key);
		answer.reject(refusal);
		await settled();
		const why = refusalText(refusal);
		const shown = lines(f)[0];
		assertEquals(shown.editFailure, why);
		assertEquals(
			store.get().toasts.map((notice) => notice.text),
			elsewhere ? [messageRefusedIn("#first", why)] : [],
		);
	});
}

for (const typed of [false, true]) {
	Deno.test(`an edit told to wait${typed ? " by /edit" : ""} is said once, off its line`, async () => {
		using f = fixture();
		const { store } = f.tab;
		const line = state.chatItem(store, "ada", "caption", true);
		state.deliver(store, f.first.key, { ...line, lineId: 7, held: true });
		f.executing(() => Promise.reject(limited()));
		if (typed) {
			const edit = (text: string) => editLine(f.tab, f.session, f.first.key, line.id, text).then(() => null);
			f.commanding(() => fakeHandle<CommandPowers>({ you: () => "ada", standingHere: () => "", editLast: edit }));
			f.submit("/edit new caption");
		} else {
			state.startChange(store, line.id, "new caption");
			f.actions.send();
		}
		await settled();
		const said = state.historyOf(store, f.first.key).filter((item) => item.kind === "sys").length;
		assertEquals(
			[lines(f)[0].editFailure, store.get().actionRefusals.size, said, store.get().toasts.length],
			typed ? [undefined, 0, 1, 0] : [undefined, 1, 0, 0],
		);
	});
}

for (const refusal of ["refused", "told to wait"] as const) {
	Deno.test(`a thread's reply ${refusal} is said in a notice, since the thread may have closed`, async () => {
		using f = fixture();
		const { store } = f.tab;
		f.actions.setDraft("a reply", "word");
		f.actions.send("word");
		await settled();
		f.completion.reject(refusal === "refused" ? new Error("the room refused it") : limited());
		await settled();
		assertEquals(store.get().toasts.length, 1);
		assertEquals(state.draftFor(store, state.draftKey(f.first.key, "word")).text, "a reply");
	});
}

Deno.test("leaving asks only about what the reader could not get back", () => {
	using f = fixture();
	const { store } = f.tab;
	const { dir, key } = f.first;
	const lost = () => {
		const losses = state.leavingLoses(store.get(), key);
		assertEquals(state.leavingLosesOn(store.get(), dir), losses, "its directory loses the same with it");
		const said = Object.entries(losses).flatMap(([what, goes]) => goes ? [what] : []);
		assertEquals(state.leavingAsks(losses), said.length > 0);
		return said;
	};
	const here = (...members: [nick: string, online: boolean][]) =>
		store.set({
			members: new Map([[key, new Map(members.map(([nick, online]) => [nick, { online, away: "" }]))]]),
		});
	const hold = (fields: { managerToken?: string; stewardToken?: string }) => {
		const convs = new Map(store.get().convs);
		const room = convs.get(key);
		if (room?.type !== "room") throw new Error("the room is missing");
		store.set({ convs: convs.set(key, { ...room, managerToken: undefined, stewardToken: undefined, ...fields }) });
	};
	here(["me", true]);
	assertEquals(lost(), [], "anybody can make a public room again by its name");
	hold({ managerToken: "manager" });
	assertEquals(lost(), ["room"], "its manager loses the room");
	here(["me", true], ["ada", true]);
	assertEquals(lost(), ["authority"], "a room that goes on keeps nothing of theirs");
	hold({ stewardToken: "moderator" });
	assertEquals(lost(), ["authority"]);
	hold({});
	assertEquals(lost(), []);
	state.setRoomPolicy(store, key, { visibility: "secret", entry: "invite-only", speaking: "moderated" });
	assertEquals(lost(), ["entry"], "its name gets nobody back in");
	here(["me", true], ["ada", false]);
	assertEquals(lost(), ["room"], "somebody offline is not in the room");
	state.setRoomMembership(store, key, { state: "joining" });
	assertEquals(lost(), ["entry"], "a room they are not in is not theirs to end");
});

Deno.test("leaving a directory asks about an invitation not answered there", () => {
	using f = fixture();
	const { store } = f.tab;
	const { dir } = f.first;
	const asks = () => state.leavingAsks(state.leavingLosesOn(store.get(), dir));
	assertEquals(asks(), false);
	store.set({ invites: [{ id: "one", dir, label: "den", from: "ada" }] });
	assertEquals(asks(), true);
});

Deno.test("leaving counts every draft, line and waiting message there, and a closing only what this page holds", () => {
	using f = fixture();
	const { store } = f.tab;
	const key = f.first.key;
	const drops = () => [state.leavingLoses(store.get(), key).unsent, state.holdsUnsentIn(store.get(), key)];
	const line = state.chatItem(store, "ada", "caption", true);
	assertEquals(drops(), [false, false]);
	state.setDraft(store, "typed", key);
	assertEquals(drops()[0], true, "a draft the session keeps goes with the conversation");
	state.startCommand(store, "/topic ", key);
	assertEquals(drops()[0], true, "so does one set aside");
	state.resumeDraft(store, key);
	state.setDraft(store, "", key);
	state.setDraft(store, "in a thread", state.draftKey(key, "word"));
	assertEquals(drops()[0], true, "so does a thread's");
	state.setDraft(store, "", state.draftKey(key, "word"));
	state.deliver(store, key, { ...line, lineId: 7, held: true });
	state.startChange(store, line.id, "caption");
	assertEquals(drops(), [false, false], "words the page wrote are not the reader's");
	state.resumeDraft(store, key);
	state.setSendWaiting(store, key, true);
	assertEquals(drops(), [true, false], "a message waiting its turn is never sent");
});
