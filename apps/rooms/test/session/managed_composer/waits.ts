// What a wait holds, and what leaves the composer beside a command or an edit.
import { assert, assertEquals } from "../../assert.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import { snapshot } from "../../support/managed_viewer.ts";
import { reloadLosesWork } from "../../../web/ui/build_reload.ts";
import { RoomsError } from "../../../lib/error_codes.ts";
import type { ManagedOperation } from "../../../web/ui/session/managed/operation.ts";
import type { RoomsManagedWorkspace } from "../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { fixture, store, tick } from "./fixture.ts";

const limited = () => new RoomsError("rate-limited", "retry-after-ms=60000; scope=message; owner=session");
const settled = async () => {
	for (let i = 0; i < 5; i++) await tick();
};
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
		assertEquals(store.activeDraft(projection).text, "second");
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
	assertEquals(store.activeDraft(f.page.projection).text, "again");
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
		assertEquals([store.activeDraft(projection).text, store.activeDraft(projection).files], ["", [file]]);
	});
}

Deno.test("a refused command the reader has typed past is offered again as the last thing sent", async () => {
	const asked = Promise.withResolvers<boolean>();
	using f = fixture({ unignore: () => asked.promise, say: () => {} });
	const { projection } = f.page;
	f.submit("/unignore ada");
	await settled();
	f.actions.setDraft("typed since");
	asked.reject(new Error("refused"));
	await settled();
	assertEquals(store.activeDraft(projection).text, "typed since");
	assertEquals(projection.get().lastSent.get(f.first.key), "/unignore ada");
});

const attached = { id: 1, name: "earlier.txt", mime: "text/plain", size: 1, width: 0, height: 0 };
for (const files of [[], [attached]]) {
	Deno.test(`a file added while changing a message holding ${files.length} is sent with the change`, async () => {
		using f = fixture();
		const { projection } = f.page;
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
		let sent: unknown = null;
		const workspace: Pick<RoomsManagedWorkspace, "prepareUpload"> = {
			prepareUpload: (_id, _revision, _conversation, caption, _previews, sources, line, keep) => {
				sent = [caption, sources.length, line, [...keep]];
				for (const source of sources) source.free();
				return Promise.resolve({ result: () => Promise.resolve() });
			},
		};
		Object.defineProperty(f.session, "current", { value: current });
		f.session.readNow = () => Promise.resolve(current);
		f.session.perform = async (_id, prepare) => {
			const prepared = await prepare(() => fakeHandle<RoomsManagedWorkspace>(workspace));
			return fakeHandle<ManagedOperation>({ result: () => prepared.result() });
		};
		const line = store.chatItem(projection, "ada", "said earlier", true);
		store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true, attachments: files });
		store.startChange(projection, line.id, "said earlier");
		f.actions.setDraft("said better");
		store.addDraftFiles(projection, [new File(["x"], "plan.txt")]);
		f.actions.send();
		await settled();
		assertEquals(sent, ["said better", 1, "7", files.map((_, i) => i)]);
		assertEquals(said(f), [], "it went as one change");
	});
}
