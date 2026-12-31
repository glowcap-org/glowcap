// Receipt knowledge is projected even when workspace refresh or recovery fails.
import { operationOf } from "../../../support/attached_link.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import { fixture, room } from "./fixture.ts";
import * as state from "../../../../web/ui/state/all.ts";
import { ResultAcquisitionError } from "../../../../web/ui/session/changes/operation.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";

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
	const original = state.chatItem(f.tab.store, "ada", "delivered", true, "unconfirmed");
	state.deliver(f.tab.store, key, { ...original, operation: "send", awaitingReceipt: true });
	const unknown = state.chatItem(f.tab.store, "ada", "still unknown", true, "unconfirmed");
	state.deliver(f.tab.store, key, { ...unknown, operation: "different" });
	const lines = () => state.historyOf(f.tab.store, key).filter((row) => row.kind === "chat");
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
		const history = state.historyOf(f.tab.store, key);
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
		state.releaseSentLine(f.tab.store, "send");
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
		const store = f.tab.store;
		const sent = state.chatItem(store, "ada", "sent", true, "unconfirmed");
		state.deliver(store, key, { ...sent, operation: "change" });
		const edited = state.chatItem(store, "ada", "before", true);
		state.deliver(store, key, {
			...edited,
			lineId: 7,
			held: true,
			pendingEdit: { operation: "change", text: "after" },
		});
		const takenBack = state.chatItem(store, "ada", "taken back", true);
		state.deliver(store, key, { ...takenBack, lineId: 8, held: true, withdrawal: "change" });
		const other = state.chatItem(store, "ada", "another change", true, "unconfirmed");
		state.deliver(store, key, { ...other, operation: "other" });
		try {
			f.end("change", verdict);
			const line = (id: number) => {
				const shown = state.historyOf(store, key).find((row) => row.id === id);
				assert(shown?.kind === "chat", "the line is shown");
				return shown;
			};
			const refusal = verdict === "receipt-lost" ? refusalText(new LocalRefusal("receipt-lost")) : undefined;
			const [s, e, w, o] = [line(sent.id), line(edited.id), line(takenBack.id), line(other.id)];
			assertEquals(
				[
					[s.state, s.operation],
					[e.text, e.pendingEdit, e.editFailure],
					[w.withdrawn, w.withdrawal, w.withdrawalFailure],
				],
				verdict === "result-expired"
					? [[undefined, undefined], ["before", undefined, undefined], [
						true,
						undefined,
						undefined,
					]]
					: [["unconfirmed", undefined], ["before", undefined, refusal], [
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
