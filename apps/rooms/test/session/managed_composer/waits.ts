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
		const f = fixture();
		const { projection } = f.page;
		try {
			const line = store.chatItem(projection, "ada", "said earlier", true);
			store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true });
			f.actions.setDraft("first");
			f.actions.send();
			await settled();
			if (queued === "edit") store.startChange(projection, line.id, "said earlier");
			f.actions.setDraft("second");
			f.actions.send();
			assert(reloadLosesWork({ projection, managedSession: null }), "a reload would drop it");
			f.completion.reject(limited());
			await settled();
			assertEquals(said(f), ["say"], "only the first was asked");
			assertEquals(store.activeDraft(projection).text, "second");
			assertEquals(projection.get().waitingSends.size, 0);
			assertEquals(projection.get().actionRefusals.size, 1);
		} finally {
			f.close();
		}
	});
}

Deno.test("a command sent during a wait does not end it", async () => {
	let ran = 0;
	const f = fixture({ unignore: () => Promise.resolve(++ran > 0), say: () => {} });
	try {
		f.actions.setDraft("first");
		f.actions.send();
		f.completion.reject(limited());
		await settled();
		f.actions.setDraft("/unignore ada");
		f.actions.send();
		await settled();
		assertEquals(ran, 1);
		f.actions.setDraft("again");
		f.actions.send();
		await settled();
		assertEquals(said(f), ["say"]);
		assertEquals(store.activeDraft(f.page.projection).text, "again");
	} finally {
		f.close();
	}
});

for (const when of ["at once", "behind a send"] as const) {
	Deno.test(`a file picked beside a command sent ${when} stays for the next line`, async () => {
		const f = fixture({ unignore: () => Promise.resolve(true), say: () => {} });
		const { projection } = f.page;
		const file = new File(["x"], "plan.txt");
		try {
			const room = store.getConv(projection, f.first.key);
			assert(room?.type === "room", "the fixture's room");
			store.put(projection, { ...room, grants: new Set(["files"]) });
			if (when === "behind a send") {
				f.actions.setDraft("first");
				f.actions.send();
				await settled();
			}
			f.actions.setDraft("/unignore ada");
			store.addDraftFiles(projection, [file]);
			f.actions.send();
			f.completion.resolve();
			await settled();
			assertEquals([store.activeDraft(projection).text, store.activeDraft(projection).files], ["", [file]]);
		} finally {
			f.close();
		}
	});
}

Deno.test("a refused command the reader has typed past is offered again as the last thing sent", async () => {
	const asked = Promise.withResolvers<boolean>();
	const f = fixture({ unignore: () => asked.promise, say: () => {} });
	const { projection } = f.page;
	try {
		f.actions.setDraft("/unignore ada");
		f.actions.send();
		await settled();
		f.actions.setDraft("typed since");
		asked.reject(new Error("refused"));
		await settled();
		assertEquals(store.activeDraft(projection).text, "typed since");
		assertEquals(projection.get().lastSent.get(f.first.key), "/unignore ada");
	} finally {
		f.close();
	}
});

const attached = { id: 1, name: "earlier.txt", mime: "text/plain", size: 1, width: 0, height: 0 };
for (const files of [[], [attached]]) {
	Deno.test(`a file added while changing a message holding ${files.length} is sent with the change`, async () => {
		const f = fixture();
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
		try {
			const line = store.chatItem(projection, "ada", "said earlier", true);
			store.deliver(projection, f.first.key, { ...line, lineId: 7, held: true, attachments: files });
			store.startChange(projection, line.id, "said earlier");
			f.actions.setDraft("said better");
			store.addDraftFiles(projection, [new File(["x"], "plan.txt")]);
			f.actions.send();
			await settled();
			assertEquals(sent, ["said better", 1, "7", files.map((_, i) => i)]);
			assertEquals(said(f), [], "it went as one change");
		} finally {
			f.close();
		}
	});
}
