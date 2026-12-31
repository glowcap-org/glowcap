// A room message whose answer was lost keeps its words on the line and can
// be sent again under the name of its first send.
/// <reference lib="dom" />
import { assertEquals } from "../../assert.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { ResultExpired } from "../../../web/ui/session/managed/changes/operation.ts";
import { fixture, store, tick } from "./fixture.ts";

/** A fixture whose one send lost its receipt, with the line it left and the
 * operations the session was asked to run. */
async function lost() {
	const f = fixture({}, { id: 7, line: "line" });
	const run = f.session.execute;
	const operations: string[] = [];
	f.executing((id) => {
		operations.push(id);
		return Promise.reject(new LocalRefusal("receipt-lost"));
	});
	f.actions.setDraft("sent as the connection broke");
	f.actions.send();
	await tick();
	const line = () => {
		const found = store.historyOf(f.page.projection, f.first.key).find((item) => item.kind === "chat");
		if (found?.kind !== "chat") throw new Error("the sent line is gone");
		return found;
	};
	return { f, operations, line, run };
}

Deno.test("a room message whose receipt was lost keeps its words on the line", async () => {
	const { f, operations, line } = await lost();
	try {
		assertEquals([line().state, line().text], ["unconfirmed", "sent as the connection broke"]);
		assertEquals(line().again, {
			name: operations[0],
			args: ["first", "sent as the connection broke", "[]", "", "", ""],
		});
		assertEquals(line().correlation, operations[0], "the room's copy still finds the line");
		assertEquals(store.draftFor(f.page.projection).text, "", "the words are not also back in the box");
	} finally {
		f.close();
	}
});

Deno.test("sending again posts the same words under the first send's name and confirms the line", async () => {
	const { f, operations, line } = await lost();
	try {
		f.executing((id, prepare, complete) => {
			operations.push(id);
			return prepare().then((operation) => complete(operation, f.after));
		});
		f.actions.retry(f.first.key, line().id);
		await tick();
		assertEquals(line().state, "sending");
		assertEquals(f.commands, [["say", ["first", "sent as the connection broke", "[]", "", "", "", operations[0]]]]);
		assertEquals(operations.length, 2);
		assertEquals(operations[0] === operations[1], false, "the second send is a request of its own");
		f.completion.resolve();
		await tick();
		assertEquals([line().state, line().operation, f.acquisitions()], [undefined, undefined, 1]);
	} finally {
		f.close();
	}
});

Deno.test("a line sent again whose result expired is confirmed without a notice", async () => {
	const { f, line, run } = await lost();
	try {
		f.page.projection.set({ toasts: [] });
		const finished: string[] = [];
		f.session.finish = (command) => void finished.push(command.id);
		f.session.actions.acquireLine = () => Promise.reject(new ResultExpired());
		Object.assign(f.session, { execute: run });
		f.actions.retry(f.first.key, line().id);
		await tick();
		assertEquals([line().state, finished.length, f.page.projection.get().toasts.length], [undefined, 1, 0]);
	} finally {
		f.close();
	}
});

Deno.test("a line sent again whose answer is lost again can still be sent again", async () => {
	const { f, operations, line } = await lost();
	try {
		f.actions.retry(f.first.key, line().id);
		await tick();
		assertEquals(operations.length, 2);
		assertEquals([line().state, line().again?.name, line().operation], ["unconfirmed", operations[0], undefined]);
		assertEquals(line().correlation, operations[0]);
	} finally {
		f.close();
	}
});
