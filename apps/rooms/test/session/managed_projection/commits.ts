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
			pendingEdit: { operation: "change", text: "after" },
		});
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
			assertEquals(
				[
					[s.state, s.operation, s.retryable],
					[e.text, e.pendingEdit, e.editFailure],
					[w.withdrawn, w.withdrawal, w.withdrawalFailure],
				],
				verdict === "result-expired"
					? [[undefined, undefined, undefined], ["before", undefined, undefined], [
						true,
						undefined,
						undefined,
					]]
					: [["unconfirmed", undefined, false], ["before", undefined, refusal], [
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
