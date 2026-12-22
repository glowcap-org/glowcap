// A line whose first send has no answer yet, or that waits as the only copy of
// what it says. What the page shows never claims more than it knows, and the
// line leaves the log only by landing or by the reader's own discard.
import { assert, assertEquals } from "../../assert.ts";
import { MAX_SCROLLBACK } from "../../../lib/limits.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import { commandRefused } from "../../../lib/text/conversation.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { TerminalObservationError } from "../../../web/ui/session/managed/operation.ts";
import { rememberRefusal } from "../../../web/ui/admission_feedback.ts";
import { hear } from "./ended.ts";
import { type Fixture, fixture, limited, lines, losesWork, plan, posting, settled, store } from "./fixture.ts";

const holding = (f: Fixture, ids: string[]) =>
	Object.defineProperty(f.session, "pending", { configurable: true, value: ids });

/** Send a line with a file and type on, with its receipt `held` or `lost`. */
async function interrupted(receipt: "held" | "lost") {
	const p = posting();
	const run = p.f.session.execute;
	let first = "";
	p.f.executing((id) => {
		first = id;
		if (receipt === "lost") return Promise.reject(hear(p.f, id, "receipt-lost"));
		holding(p.f, [id]);
		return Promise.reject(new Error("the connection broke"));
	});
	p.f.actions.setDraft("first");
	store.addDraftFiles(p.f.page.projection, [plan()]);
	p.f.actions.send();
	p.f.actions.setDraft("typed since");
	await settled();
	Object.assign(p.f.session, { execute: run });
	return { ...p, first };
}

for (const verdict of ["not-sent", "receipt-lost"] as const) {
	Deno.test(`a held send with a file that ends ${verdict} is sent again from its line`, async () => {
		const { f, uploads, answers, first } = await interrupted("held");
		using _ = f;
		const [line] = lines(f);
		assertEquals([line.state, line.operation], ["unconfirmed", first]);
		assert(losesWork(f), "its file is on this page alone");
		f.actions.withdraw(f.first.key, line.id);
		assertEquals(lines(f).length, 1, "the held receipt settles it first");
		f.session.completeOperation = (id) => Promise.reject(hear(f, id, verdict));
		f.actions.retry(f.first.key, line.id);
		await settled();
		assertEquals(
			[lines(f)[0].state, lines(f)[0].operation],
			[verdict === "not-sent" ? "failed" : "unconfirmed", undefined],
		);
		f.actions.retry(f.first.key, line.id);
		await settled();
		assertEquals(uploads, [{ text: "first", files: 1, keep: [] }]);
		answers[0].resolve();
		await settled();
		assertEquals([lines(f)[0].state, lines(f)[0].unsent], [undefined, undefined]);
	});
}

Deno.test("words in doubt that arrive while they are sent again are no longer unsent", async () => {
	using f = fixture();
	const { projection } = f.page;
	f.executing(async (id, prepare) => {
		await prepare();
		throw hear(f, id, "receipt-lost");
	});
	f.submit("first");
	await settled();
	const again = Promise.withResolvers<void>();
	f.executing(async (_id, prepare) => {
		await prepare();
		await again.promise;
	});
	const [line] = lines(f);
	assertEquals([line.state, losesWork(f)], ["unconfirmed", true]);
	f.actions.retry(f.first.key, line.id);
	await settled();
	store.updateItem(projection, f.first.key, line.id, { lineId: 9, correlation: undefined });
	again.reject(new Error("refused"));
	await settled();
	assertEquals([lines(f)[0].state, lines(f)[0].unsent, losesWork(f)], [undefined, undefined, false]);
});

for (const refused of ["by a wait already running", "by the room"] as const) {
	Deno.test(`a line in doubt sent again and refused ${refused} is still in doubt`, async () => {
		const { f, uploads, answers, first } = await interrupted("lost");
		using _ = f;
		const { projection } = f.page;
		const [line] = lines(f);
		assertEquals([line.state, line.correlation], ["unconfirmed", first]);
		if (refused === "by a wait already running") {
			rememberRefusal(projection, `send:${f.first.key}`, limited());
		}
		f.actions.retry(f.first.key, line.id);
		await settled();
		if (refused === "by the room") answers[0].reject(new Error("refused"));
		await settled();
		assertEquals(uploads.length, refused === "by the room" ? 1 : 0);
		const [after] = lines(f);
		assertEquals([after.state, after.correlation, after.unsent != null], ["unconfirmed", first, true]);
	});
}

Deno.test("a line whose first copy arrives while it is sent again has landed, whatever the second meets", async () => {
	const { f, answers } = await interrupted("lost");
	using _ = f;
	const [line] = lines(f);
	f.actions.retry(f.first.key, line.id);
	await settled();
	store.updateItem(f.page.projection, f.first.key, line.id, { lineId: 9, correlation: undefined });
	answers[0].reject(new Error("refused"));
	await settled();
	assertEquals([lines(f)[0].state, lines(f)[0].unsent], [undefined, undefined]);
});

Deno.test("a final failure to learn a send's outcome leaves its line to send again", async () => {
	const { f, uploads } = posting();
	using _ = f;
	const run = f.session.execute;
	f.executing(() => Promise.reject(new TerminalObservationError("the connection ended")));
	f.submit("first", plan());
	await settled();
	Object.assign(f.session, { execute: run });
	assertEquals([lines(f)[0].state, lines(f)[0].operation], ["unconfirmed", undefined]);
	f.actions.retry(f.first.key, lines(f)[0].id);
	await settled();
	assertEquals(uploads.length, 1);
});

Deno.test("sending a waiting line again puts away the refusal it met, and no other draft holds it", async () => {
	const { f, uploads, answers } = posting();
	using _ = f;
	const { projection } = f.page;
	f.submit("first", plan());
	await settled();
	f.actions.setDraft("typed since");
	answers[0].reject(new RoomsError("request-too-large", ""));
	await settled();
	rememberRefusal(projection, `send:${f.first.key}`, new RoomsError("request-too-large", ""));
	f.session.drafts.flush = () => Promise.reject(new Error("changed in another tab"));
	f.actions.retry(f.first.key, lines(f)[0].id);
	await settled();
	assertEquals([uploads.length, projection.get().actionRefusals.size], [2, 0]);
	answers[1].resolve();
	await settled();
	assertEquals([lines(f)[0].state, projection.get().toasts.length], [undefined, 0]);
});

Deno.test("clearing and a busy room leave a line nobody else has", async () => {
	const { f, answers } = posting();
	using _ = f;
	const { projection } = f.page;
	const key = f.first.key;
	const said = (text: string) => store.deliver(projection, key, store.chatItem(projection, "bo", text, false));
	f.submit("first", plan());
	await settled();
	f.actions.setDraft("typed since");
	said("hello");
	store.clearHistory(projection, key);
	assertEquals(lines(f).map((line) => line.text), ["first"], "one on its way stays");
	answers[0].reject(new Error("refused"));
	await settled();
	store.clearHistory(projection, key);
	assertEquals(lines(f).map((line) => [line.text, line.unsent != null]), [["first", true]]);
	for (let at = 0; at < MAX_SCROLLBACK + 2; at++) said(String(at));
	assertEquals([lines(f).length, lines(f)[0].text, lines(f)[1].text], [MAX_SCROLLBACK, "first", "3"]);
});

/** A plain room message whose answer was lost, with no receipt held. */
async function lostLine() {
	const f = fixture({}, { id: 7, line: "line" });
	f.executing(() => Promise.reject(new LocalRefusal("receipt-lost")));
	f.submit("first");
	await settled();
	assertEquals([lines(f)[0].state, lines(f)[0].again != null], ["unconfirmed", true]);
	return f;
}

Deno.test("a plain line sent again keeps to its composer's wait, and one it meets holds the composer", async () => {
	using f = await lostLine();
	let sends = 0;
	f.executing(() => {
		sends++;
		return Promise.reject(limited());
	});
	for (let press = 0; press < 3; press++) {
		f.actions.retry(f.first.key, lines(f)[0].id);
		await settled();
	}
	assertEquals([sends, lines(f)[0].state], [1, "unconfirmed"]);
	f.submit("next");
	await settled();
	assertEquals([sends, store.activeDraft(f.page.projection).text], [1, "next"]);
});

Deno.test("a plain line sent again is settled by the receipt the session holds for it", async () => {
	using f = await lostLine();
	f.executing((id) => {
		holding(f, [id]);
		return Promise.reject(new Error("the connection broke"));
	});
	f.actions.retry(f.first.key, lines(f)[0].id);
	await settled();
	const { operation } = lines(f)[0];
	assert(operation != null, "the line keeps the receipt's name");
	store.confirmSentOperations(f.page.projection, new Set([operation]));
	assertEquals(lines(f)[0].state, undefined);
});

Deno.test("a plain line whose first copy arrives while it is sent again has landed", async () => {
	using f = await lostLine();
	const answer = Promise.withResolvers<void>();
	f.executing(() => answer.promise);
	f.actions.retry(f.first.key, lines(f)[0].id);
	store.updateItem(f.page.projection, f.first.key, lines(f)[0].id, { lineId: 9, correlation: undefined });
	answer.reject(new Error("the connection broke"));
	await settled();
	assertEquals(lines(f)[0].state, undefined);
});

Deno.test("a command refused at once after the reader typed on is repeated in its refusal", async () => {
	using f = fixture({ directories: () => [] });
	f.submit("first");
	await settled();
	f.submit("/list nowhere");
	f.actions.setDraft("typed since");
	f.completion.resolve();
	await settled();
	const said = store.historyOf(f.page.projection, f.first.key).at(-1);
	assert(
		said?.kind === "sys" && said.text.startsWith(commandRefused("/list nowhere", "")),
		`the refusal says ${said?.kind === "sys" ? said.text : said?.kind}`,
	);
});

for (const typed of [false, true]) {
	Deno.test(`a refused command ${typed ? "typed past is repeated" : "back in the composer is not repeated"} in its refusal`, async () => {
		const refusal = new RoomsError("no-such-room", "");
		const answer = Promise.withResolvers<boolean>();
		using f = fixture({ unignore: () => answer.promise, say: () => {} });
		f.submit("/unignore ada");
		if (typed) f.actions.setDraft("typed since");
		answer.reject(refusal);
		await settled();
		const why = refusalText(refusal);
		assertEquals(
			store.historyOf(f.page.projection, f.first.key).map((item) => item.text),
			[typed ? commandRefused("/unignore ada", why) : why],
		);
		const { lastSent, toasts } = f.page.projection.get();
		assertEquals(
			[store.activeDraft(f.page.projection).text, lastSent.get(f.first.key), toasts.length],
			typed ? ["typed since", "/unignore ada", 0] : ["/unignore ada", undefined, 0],
		);
	});
}

Deno.test("a message with a file whose answer was lost stays on its line, not in the composer", async () => {
	const { f } = posting();
	using _ = f;
	f.executing(() => Promise.reject(new LocalRefusal("receipt-lost")));
	f.submit("first", plan());
	await settled();
	assertEquals([lines(f)[0].state, lines(f)[0].unsent?.submitted.files.length], ["unconfirmed", 1]);
	const draft = store.activeDraft(f.page.projection);
	assertEquals([draft.text, draft.files.length], ["", 0]);
});
