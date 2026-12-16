// Receipt knowledge is projected even when workspace refresh or recovery fails.
import { operationOf } from "../../support/managed_link.ts";
import { assert, assertEquals } from "../../assert.ts";
import { fixture, room } from "./fixture.ts";
import * as store from "../../../web/ui/store.ts";
import { ResultAcquisitionError } from "../../../web/ui/session/managed/operation.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";

Deno.test("commit observation settles a pending bubble without names or a new workspace revision", async () => {
	const f = fixture(room());
	let status = "pending";
	let interrupted = false;
	const operation = operationOf("send", {
		status: () => interrupted ? Promise.reject(new Error("status unavailable")) : Promise.resolve(status),
		free() {},
	});
	f.operations.push(operation);
	const key = f.selected().key;
	const original = store.chatItem(f.page.projection, "ada", "delivered", true, "unconfirmed");
	store.deliver(f.page.projection, key, { ...original, operation: "send", awaitingReceipt: true, retryable: true });
	const unknown = store.chatItem(f.page.projection, "ada", "still unknown", true, "unconfirmed");
	store.deliver(f.page.projection, key, { ...unknown, operation: "different" });
	const lines = () => store.historyOf(f.page.projection, key).filter((row) => row.kind === "chat");
	try {
		await operation.status();
		f.projection.apply();
		assertEquals(lines()[0].state, "unconfirmed");
		status = "committed";
		await operation.status();
		f.projection.apply();
		assertEquals(lines().map((row) => [row.state, row.lineId, row.held, row.operation]), [
			[undefined, undefined, undefined, undefined],
			["unconfirmed", undefined, undefined, "different"],
		]);
		interrupted = true;
		const failure = (await Promise.allSettled([operation.status()]))[0];
		assert(
			failure.status === "rejected" && failure.reason instanceof ResultAcquisitionError,
			"commit survives failed observation",
		);
		const history = store.historyOf(f.page.projection, key);
		const iterate = history[Symbol.iterator].bind(history);
		let scans = 0;
		Object.defineProperty(history, Symbol.iterator, {
			configurable: true,
			value: () => {
				scans++;
				return iterate();
			},
		});
		f.projection.apply();
		assertEquals(scans, 0, "a presented commit does not rescan history on later wakes");
		Reflect.deleteProperty(history, Symbol.iterator);
		store.releaseSentLine(f.page.projection, "send");
		assertEquals(lines()[0].state, undefined, "letting go of controls cannot erase delivery");
	} finally {
		await operation.close();
		f.close();
	}
});

for (const verdict of ["result-expired", "receipt-lost"] as const) {
	Deno.test(`a ${verdict} verdict ends every line that shows the change, once, where the page hears it`, () => {
		const f = fixture(room());
		const stop = f.projection.bind();
		const key = f.selected().key;
		const projection = f.page.projection;
		const sent = store.chatItem(projection, "ada", "sent", true, "unconfirmed");
		store.deliver(projection, key, { ...sent, operation: "change", retryable: true });
		const edited = store.chatItem(projection, "ada", "before", true);
		store.deliver(projection, key, {
			...edited,
			lineId: 7,
			held: true,
			pendingEdit: { operation: "change", text: "after", from: "before" },
		});
		// An edit whose line another tab changed since it began.
		const overtaken = store.chatItem(projection, "ada", "changed elsewhere", true);
		store.deliver(projection, key, {
			...overtaken,
			lineId: 9,
			held: true,
			pendingEdit: { operation: "change", text: "after", from: "before" },
		});
		// A send the room's copy already folded into.
		const echoed = store.chatItem(projection, "ada", "echoed", true, "sending");
		store.deliver(projection, key, { ...echoed, operation: "change", lineId: 10, awaitingReceipt: true });
		const takenBack = store.chatItem(projection, "ada", "taken back", true);
		store.deliver(projection, key, { ...takenBack, lineId: 8, held: true, withdrawal: "change" });
		const other = store.chatItem(projection, "ada", "another change", true, "unconfirmed");
		store.deliver(projection, key, { ...other, operation: "other", retryable: true });
		try {
			f.end("change", verdict);
			const line = (id: number) => {
				const shown = store.historyOf(projection, key).find((row) => row.id === id);
				assert(shown?.kind === "chat", "the line is shown");
				return shown;
			};
			const refusal = verdict === "receipt-lost" ? refusalText(new LocalRefusal("receipt-lost")) : undefined;
			const [s, e, w, o] = [line(sent.id), line(edited.id), line(takenBack.id), line(other.id)];
			const [v, h] = [line(overtaken.id), line(echoed.id)];
			assertEquals(
				[[v.text, v.edited, v.pendingEdit], [h.state, h.operation, h.lineId, h.awaitingReceipt]],
				[["changed elsewhere", undefined, undefined], [undefined, undefined, 10, undefined]],
				"a newer copy of an edited line wins, and a send the room echoed arrived",
			);
			assertEquals(
				[
					[s.state, s.operation, s.retryable],
					[e.text, e.edited, e.pendingEdit, e.editFailure],
					[w.withdrawn, w.withdrawal, w.withdrawalFailure],
				],
				verdict === "result-expired"
					? [[undefined, undefined, undefined], ["after", true, undefined, undefined], [
						true,
						undefined,
						undefined,
					]]
					: [["unconfirmed", undefined, false], ["before", undefined, undefined, refusal], [
						undefined,
						undefined,
						refusal,
					]],
			);
			assertEquals([o.state, o.operation], ["unconfirmed", "other"], "another change keeps its line");
		} finally {
			stop();
			f.close();
		}
	});
}

/** The room's copy of a line `ada` said or changed, numbered `id`. */
function copy(f: ReturnType<typeof fixture>, cursor: string, line: {
	id: number;
	text: string;
	change: "said" | "edited";
	operation?: string;
	place?: string;
}): void {
	f.projection.activity({
		cursor,
		event: {
			at: Number(cursor),
			target: { kind: "room", id: room().id },
			notice: {
				kind: "line",
				from: "ada",
				text: line.text,
				marker: { id: line.id, change: line.change },
				...(line.operation == null ? {} : { metadata: { operation: line.operation } }),
				...(line.place == null ? {} : { place: line.place }),
			},
		},
	}, false);
}

Deno.test("a room's copy that arrives after its change may not have gone through settles the line it shows", () => {
	const f = fixture(room());
	const stop = f.projection.bind();
	const projection = f.page.projection;
	const key = f.selected().key;
	try {
		const sent = store.chatItem(projection, "ada", "late", true, "sending");
		store.deliver(projection, key, { ...sent, operation: "send", awaitingReceipt: true });
		const edited = store.chatItem(projection, "ada", "before", true);
		store.deliver(projection, key, {
			...edited,
			lineId: 7,
			held: true,
			pendingEdit: { operation: "edit", text: "after", from: "before" },
		});
		f.end("send", "receipt-lost");
		f.end("edit", "receipt-lost");
		copy(f, "1", { id: 4, text: "late", change: "said", operation: "send" });
		copy(f, "2", { id: 7, text: "after", change: "edited" });
		const chat = store.historyOf(projection, key).filter((item) => item.kind === "chat");
		assertEquals(
			chat.map((item) => [item.id, item.text, item.state, item.lineId, item.editFailure]),
			[[sent.id, "late", undefined, 4, undefined], [edited.id, "after", undefined, 7, undefined]],
			"the late copy folds into its bubble, and the edited line says nothing failed",
		);
		assertEquals(store.holdsCopy(projection, "send"), true, "the room's lines hold the send's copy");
	} finally {
		stop();
		f.close();
	}
});

// The room's copy says what the send became, which differs from the words
// typed for a command or a line addressed to some of the room.
for (
	const [sent, words, said, typed] of [
		["a line", "late", "late", false],
		["a line", "late", "late", true],
		["/shrug", "/shrug", "¯\\_(ツ)_/¯", false],
		["a line addressed to some of the room", "late", "bo, cy: late", false],
	] as const
) {
	Deno.test(
		`words a reloaded page put back for ${sent} ${
			typed ? "and changed since stay" : "clear"
		} when its copy arrives`,
		() => {
			const f = fixture(room());
			const stop = f.projection.bind();
			const projection = f.page.projection;
			const row = f.selected();
			const key = store.draftKey(row.key);
			try {
				store.setDraft(projection, typed ? `${words}, changed` : words, key);
				f.restored(row.persistId, "send", words);
				copy(f, "1", { id: 4, text: said, change: "said", operation: "send" });
				assertEquals(store.draftFor(projection, key).text, typed ? `${words}, changed` : "");
			} finally {
				stop();
				f.close();
			}
		},
	);
}

Deno.test("words a reloaded page put back for a thread reply clear from that thread's box when its copy arrives", () => {
	const f = fixture(room());
	const stop = f.projection.bind();
	const projection = f.page.projection;
	const row = f.selected();
	const word = "e".repeat(32);
	const main = store.draftKey(row.key);
	const thread = store.draftKey(row.key, word);
	try {
		store.setDraft(projection, "a reply", main);
		store.setDraft(projection, "a reply", thread);
		f.restored(store.draftKey(row.persistId, word), "send", "a reply");
		copy(f, "1", { id: 4, text: "a reply", change: "said", operation: "send", place: `in:${word}` });
		assertEquals(
			[store.draftFor(projection, thread).text, store.draftFor(projection, main).text],
			["", "a reply"],
		);
	} finally {
		stop();
		f.close();
	}
});

Deno.test("an edit whose copy already shows its words ends as went through when its receipt leaves", () => {
	const f = fixture(room());
	const stop = f.projection.bind();
	const projection = f.page.projection;
	const key = f.selected().key;
	try {
		const line = store.chatItem(projection, "ada", "before", true);
		store.deliver(projection, key, {
			...line,
			lineId: 7,
			held: true,
			pendingEdit: { operation: "edit", text: "after", from: "before" },
		});
		copy(f, "1", { id: 7, text: "after", change: "edited" });
		f.end("edit", "receipt-lost");
		const shown = store.historyOf(projection, key).find((item) => item.id === line.id);
		assert(shown?.kind === "chat", "the line is shown");
		assertEquals([shown.text, shown.edited, shown.pendingEdit, shown.editFailure], [
			"after",
			true,
			undefined,
			undefined,
		]);
	} finally {
		stop();
		f.close();
	}
});

Deno.test("a change that never went out ends as failed with the words that say so", () => {
	const f = fixture(room());
	const stop = f.projection.bind();
	const projection = f.page.projection;
	const key = f.selected().key;
	try {
		const sent = store.chatItem(projection, "ada", "held back", true, "unconfirmed");
		store.deliver(projection, key, { ...sent, operation: "change", retryable: true });
		const edited = store.chatItem(projection, "ada", "before", true);
		store.deliver(projection, key, {
			...edited,
			lineId: 7,
			held: true,
			pendingEdit: { operation: "change", text: "after", from: "before" },
		});
		f.end("change", "not-sent");
		const [s, e] = [sent.id, edited.id].map((id) =>
			store.historyOf(projection, key).find((item) => item.id === id)
		);
		assert(s?.kind === "chat" && e?.kind === "chat", "the lines are shown");
		const refusal = refusalText(new LocalRefusal("not-sent"));
		assertEquals(
			[[s.state, s.operation, s.retryable, s.correlation], [e.text, e.editFailure]],
			[["failed", undefined, false, undefined], ["before", refusal]],
		);
	} finally {
		stop();
		f.close();
	}
});

Deno.test("a send that never went out keeps its words as a failed bubble when no bubble shows it", () => {
	const f = fixture(room());
	const stop = f.projection.bind();
	const projection = f.page.projection;
	const key = f.selected().key;
	const conversation = f.selected().persistId;
	try {
		const shown = store.chatItem(projection, "ada", "shown here", true, "unconfirmed");
		store.deliver(projection, key, { ...shown, operation: "shown", retryable: true });
		const words = "words that were longer than the recovery card quotes, and only here";
		f.end("reloaded", "not-sent", { conversation, text: words });
		f.end("shown", "not-sent", { conversation, text: "shown here" });
		const chat = store.historyOf(projection, key).filter((item) => item.kind === "chat");
		assertEquals(
			chat.map((item) => [item.text, item.mine, item.state, item.retryable]),
			[["shown here", true, "failed", false], [words, true, "failed", false]],
			"the words come back once, where a bubble shows them",
		);
	} finally {
		stop();
		f.close();
	}
});
