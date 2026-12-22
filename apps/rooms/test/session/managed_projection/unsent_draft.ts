// A draft the session never took is this page's alone, so a conversation closed
// from another tab says that the words went with it.
import { assertEquals } from "../../assert.ts";
import { unsentGone } from "../../../lib/text/conversation.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import { room } from "./fixture.ts";

const { RoomsPage } = await import("../../../web/ui/page.ts");
const { ManagedProjection } = await import("../../../web/ui/session/managed/projection.ts");
const { presentationFiles } = await import("../../../web/ui/session/managed/files.ts");

for (
	const [draft, words, status] of [
		["the session refused", "a long message", "refused"],
		["the session kept", "a long message", "committed"],
		["emptied before the session refused it", " ", "refused"],
	] as const
) {
	Deno.test(`a room closed elsewhere over a draft ${draft}`, async () => {
		let current = snapshot();
		const row = room();
		current.intent.directories = [
			{ id: row.directory, access: "a", home: true, nick: "ada", nickAllocation: "exact", standing: null },
		];
		current.intent.conversations = [row];
		current.intent.active = row.id;
		const session = viewer({
			snapshot: () => Promise.resolve(current),
			prepareCommand: () =>
				Promise.resolve({
					submit: () =>
						Promise.resolve(status === "refused" ? { status, reason: "storage is full" } : { status }),
					status: () => Promise.resolve("committed"),
					result: () => Promise.resolve(null),
					free() {},
				}),
		});
		await session.readNow();
		const page = new RoomsPage();
		const files = presentationFiles(page.projection, () => null);
		const projection = new ManagedProjection(page, session, files, () => {}, () => {});
		try {
			projection.apply();
			session.drafts.stage(row.id, words);
			const [written] = await Promise.allSettled([session.drafts.flush(row.id)]);
			assertEquals(written.status, status === "refused" ? "rejected" : "fulfilled");
			current = { ...current, revision: "99", intent: { ...current.intent, conversations: [], active: null } };
			await session.readNow();
			projection.apply();
			const { convs, toasts } = page.projection.get();
			assertEquals(convs.size, 0);
			const lost = status === "refused" && words.trim() !== "";
			assertEquals(toasts.map((notice) => notice.text), lost ? [unsentGone("#garden")] : []);
		} finally {
			files.close();
			await session.close();
		}
	});
}
