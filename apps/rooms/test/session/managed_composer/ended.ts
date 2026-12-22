// A change whose receipt the session no longer holds ends what shows it, and the
// composer's own settlement agrees: a send or change the page saw commit was
// delivered and its words cleared, and a draft lets go of an id the session no
// longer holds.
import { assert, assertEquals } from "../../assert.ts";
import { type ReceiptVerdict, verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { fixture, lines, settled, store, tick } from "./fixture.ts";
import {
	ResultAcquisitionError,
	ResultExpired,
	TerminalObservationError,
} from "../../../web/ui/session/managed/operation.ts";
import { saidOnLine } from "../../../web/ui/session/managed/send_refusals.ts";

/** End `id` on the page as the projection does when the session hears the
 * verdict, before the gesture hears it. */
export function hear(f: ReturnType<typeof fixture>, id: string, verdict: ReceiptVerdict): Error {
	Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
	store.endChange(
		f.page.projection,
		id,
		verdict === "result-expired"
			? { committed: true }
			: { committed: false, refusal: refusalText(verdictRefusal(verdict)), notSent: verdict === "not-sent" },
	);
	return verdictRefusal(verdict);
}

for (const verdict of ["result-expired", "receipt-lost"] as const) {
	Deno.test(`a send whose receipt left the session after a relink ends as ${verdict}`, async () => {
		const f = fixture();
		try {
			f.executing((id) => Promise.reject(hear(f, id, verdict)));
			f.actions.setDraft("sent as the link was replaced");
			f.actions.send();
			await tick();
			const line = store.historyOf(f.page.projection, f.first.key).find((item) => item.kind === "chat");
			assert(line?.kind === "chat", "the line is still shown");
			assertEquals(
				[line.state, line.retryable, line.operation, store.activeDraft(f.page.projection).text],
				verdict === "result-expired"
					? [undefined, undefined, undefined, ""]
					: ["unconfirmed", false, undefined, ""],
				"a delivered send is confirmed, and a lost one keeps its words on its line",
			);
		} finally {
			f.close();
		}
	});

	for (const kind of ["edit", "refile"] as const) {
		for (const entry of ["first press", "retry"] as const) {
			Deno.test(`a draft that ${kind}s a line and ends as ${verdict} at its ${entry} settles its words`, async () => {
				const f = fixture();
				const asked: string[] = [];
				const ran: string[] = [];
				try {
					const original = store.chatItem(f.page.projection, "ada", "caption", true);
					store.deliver(f.page.projection, f.first.key, { ...original, lineId: 7, held: true });
					if (kind === "edit") store.startChange(f.page.projection, original.id, "new caption");
					else store.startRefile(f.page.projection, original.id, "new caption", []);
					f.executing((id) => {
						ran.push(id);
						if (entry === "first press" || ran.length > 1) return Promise.reject(hear(f, id, verdict));
						Object.defineProperty(f.session, "pending", { configurable: true, value: [id] });
						return Promise.reject(new Error("admission acknowledgement lost"));
					});
					f.session.completeOperation = (id: string) => {
						asked.push(id);
						const refusal = hear(f, id, verdict);
						return verdict === "result-expired" ? Promise.resolve(true) : Promise.reject(refusal);
					};
					for (let press = 0; press < 3; press++) {
						f.actions.send();
						await tick();
					}
					const draft = store.activeDraft(f.page.projection);
					const presses = entry === "retry" && verdict === "receipt-lost"
						? 2
						: verdict === "receipt-lost"
						? 3
						: 1;
					assertEquals(
						[asked, ran.length, draft.text, draft.changing],
						[
							entry === "retry" ? [ran[0]] : [],
							presses,
							...(verdict === "result-expired" ? ["", undefined] : ["new caption", original.id]),
						],
						"a change that went through clears its words, and one that may not have keeps them for a change of its own",
					);
				} finally {
					f.close();
				}
			});
		}
	}
}

for (
	const [name, ended, back, says] of [
		["whose result expired went through, so its text is not offered again", new ResultExpired(), "", null],
		[
			"whose result failed went through, so its text is not offered again",
			new ResultAcquisitionError(null, new Error("cut off"), "effect-result"),
			"",
			null,
		],
		[
			"whose outcome is unknown keeps its text and says to look first",
			new TerminalObservationError("cut off"),
			"/unignore ada",
			"receipt-lost",
		],
	] as const
) {
	Deno.test(`a command ${name}`, async () => {
		const f = fixture({ unignore: () => Promise.reject(ended), say: () => {} });
		try {
			f.actions.setDraft("/unignore ada");
			f.actions.send();
			await tick();
			assertEquals(store.activeDraft(f.page.projection).text, back);
			const said = store.historyOf(f.page.projection, f.first.key).map((item) => item.text);
			const why = refusalText(says == null ? ended : new LocalRefusal(says, { cause: ended }));
			assertEquals([said, f.page.projection.get().toasts.length], [[why], 0]);
		} finally {
			f.close();
		}
	});
}

Deno.test("a send that never left says that, and not what an earlier try met", async () => {
	using f = fixture();
	let id = "";
	f.executing((operation) => {
		id = operation;
		Object.defineProperty(f.session, "pending", { configurable: true, value: [operation] });
		return Promise.reject(new Error("the connection broke"));
	});
	f.submit("hello");
	await settled();
	const shown = () => lines(f).map((line) => [line.state, line.sendFailure]);
	assertEquals(shown(), [["unconfirmed", refusalText(new Error("the connection broke"))]]);
	hear(f, id, "not-sent");
	assertEquals(shown(), [["failed", refusalText(new LocalRefusal("not-sent"))]]);
});

Deno.test("a command that shows its own failure gets its text back and says nothing more", async () => {
	const shown = new Error("refused");
	saidOnLine(shown);
	const f = fixture({ editLast: () => Promise.reject(shown), say: () => {} });
	try {
		f.actions.setDraft("/edit the corrected words");
		f.actions.send();
		await tick();
		assertEquals(store.activeDraft(f.page.projection).text, "/edit the corrected words");
		assertEquals(f.page.projection.get().toasts.length, 0);
		assertEquals(store.historyOf(f.page.projection, f.first.key).length, 0);
	} finally {
		f.close();
	}
});
