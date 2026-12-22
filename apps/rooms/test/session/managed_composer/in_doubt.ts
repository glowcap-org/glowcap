// A line whose first send has no answer yet, or that waits as the only copy of
// what it says. What the page shows never claims more than it knows, and the
// line leaves the log only by landing or by the reader's own discard.
import { assert, assertEquals } from "../../assert.ts";
import { MAX_SCROLLBACK } from "../../../lib/limits.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import { commandRefused } from "../../../lib/text/conversation.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { TerminalObservationError } from "../../../web/ui/session/managed/operation.ts";
import { rememberRefusal } from "../../../web/ui/admission_feedback.ts";
import { hear } from "./ended.ts";
import { fixture, store } from "./fixture.ts";
import { type Fixture, lines, losesWork, plan, posting, settled } from "./unsent.ts";

const wait = () => new RoomsError("rate-limited", "retry-after-ms=60000; scope=message; owner=session");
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
		try {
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
		} finally {
			f.close();
		}
	});
}

for (const refused of ["by a wait already running", "by the room"] as const) {
	Deno.test(`a line in doubt sent again and refused ${refused} is still in doubt`, async () => {
		const { f, uploads, answers, first } = await interrupted("lost");
		const { projection } = f.page;
		try {
			const [line] = lines(f);
			assertEquals([line.state, line.correlation], ["unconfirmed", first]);
			if (refused === "by a wait already running") {
				rememberRefusal(projection, `send:${f.first.key}`, wait());
			}
			f.actions.retry(f.first.key, line.id);
			await settled();
			if (refused === "by the room") answers[0].reject(new Error("refused"));
			await settled();
			assertEquals(uploads.length, refused === "by the room" ? 1 : 0);
			const [after] = lines(f);
			assertEquals([after.state, after.correlation, after.unsent != null], ["unconfirmed", first, true]);
		} finally {
			f.close();
		}
	});
}

Deno.test("a line whose first copy arrives while it is sent again has landed, whatever the second meets", async () => {
	const { f, answers } = await interrupted("lost");
	try {
		const [line] = lines(f);
		f.actions.retry(f.first.key, line.id);
		await settled();
		store.updateItem(f.page.projection, f.first.key, line.id, { lineId: 9, correlation: undefined });
		answers[0].reject(new Error("refused"));
		await settled();
		assertEquals([lines(f)[0].state, lines(f)[0].unsent], [undefined, undefined]);
	} finally {
		f.close();
	}
});

Deno.test("a final failure to learn a send's outcome leaves its line to send again", async () => {
	const { f, uploads } = posting();
	const run = f.session.execute;
	try {
		f.executing(() => Promise.reject(new TerminalObservationError("the connection ended")));
		f.actions.setDraft("first");
		store.addDraftFiles(f.page.projection, [plan()]);
		f.actions.send();
		await settled();
		Object.assign(f.session, { execute: run });
		assertEquals([lines(f)[0].state, lines(f)[0].operation], ["unconfirmed", undefined]);
		f.actions.retry(f.first.key, lines(f)[0].id);
		await settled();
		assertEquals(uploads.length, 1);
	} finally {
		f.close();
	}
});

Deno.test("sending a waiting line again puts away the refusal it met, and no other draft holds it", async () => {
	const { f, uploads, answers } = posting();
	const { projection } = f.page;
	try {
		f.actions.setDraft("first");
		store.addDraftFiles(projection, [plan()]);
		f.actions.send();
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
	} finally {
		f.close();
	}
});

Deno.test("clearing and a busy room leave a line nobody else has", async () => {
	const { f, answers } = posting();
	const { projection } = f.page;
	const key = f.first.key;
	const said = (text: string) => store.deliver(projection, key, store.chatItem(projection, "bo", text, false));
	try {
		f.actions.setDraft("first");
		store.addDraftFiles(projection, [plan()]);
		f.actions.send();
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
	} finally {
		f.close();
	}
});

for (const typed of [false, true]) {
	Deno.test(`a refused command ${typed ? "typed past is repeated" : "back in the composer is not repeated"} in its refusal`, async () => {
		const refusal = new RoomsError("no-such-room", "");
		const answer = Promise.withResolvers<boolean>();
		const f = fixture({ unignore: () => answer.promise, say: () => {} });
		try {
			f.actions.setDraft("/unignore ada");
			f.actions.send();
			if (typed) f.actions.setDraft("typed since");
			answer.reject(refusal);
			await settled();
			const why = refusalText(refusal);
			assertEquals(
				store.historyOf(f.page.projection, f.first.key).map((item) => item.text),
				[typed ? commandRefused("/unignore ada", why) : why],
			);
		} finally {
			f.close();
		}
	});
}
