// A send the composer waits on hears how letting it go ended while the session
// still holds it, and its words come back unless it went through.
import { assertEquals } from "../../assert.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import type { RoomsManagedCommand } from "../../../../../zig-out/wasm/rooms/rooms_browser.js";

const store = await import("../../../web/ui/store.ts");
const { RoomsPage } = await import("../../../web/ui/page.ts");
const { composerWaits } = await import("../../../web/ui/session/managed/composer_waits.ts");
const { dirId } = await import("../../../web/ui/directory.ts");

for (
	const [status, copied, verdict] of [
		["unsent", false, "not-sent"],
		["failed", false, "receipt-lost"],
		["failed", true, "result-expired"],
	] as const
) {
	Deno.test(`a held send let go from the card as ${verdict} hears it while held`, async () => {
		const session = viewer({
			snapshot: () => Promise.resolve(snapshot()),
			recoverEffect: () =>
				Promise.resolve({
					status: () => Promise.resolve(status),
					originalIntent: () => null,
					release: () => Promise.resolve("released"),
					free() {},
				}),
		});
		const held = fakeHandle<RoomsManagedCommand>({
			local: false,
			submit: () => Promise.resolve({ status: "unknown" }),
			status: () => Promise.resolve("failed"),
			originalIntent: () => null,
			free() {},
		});
		await session.perform("held", () => Promise.resolve(held)).catch(() => {});
		const page = new RoomsPage();
		const key = "a conversation";
		const cleared = store.draftFor(page.projection, key);
		// Whether the session still held the change when each listener heard it.
		const ended: [boolean, string][] = [];
		const given: boolean[] = [];
		session.effects.onEnded((_id, end) => ended.push([session.pending.includes("held"), end.verdict]));
		// The room's lines the page shows hold the copy of the send, so it went through.
		const stop = session.effects.copies.read((id) => store.holdsCopy(page.projection, id));
		if (copied) {
			const room = store.ensureRoom(page.projection, dirId("directory"), "garden", { persistId: "room" });
			store.deliver(page.projection, room.key, {
				...store.chatItem(page.projection, "ada", "hi", true),
				...store.withCopy(page.projection, room.key, undefined, "held"),
			});
		}
		const waits = composerWaits(page.projection, session, () => false, () => {});
		waits.awaitEnd("held", key, cleared, () => given.push(session.pending.includes("held")));
		try {
			await session.releaseOperation("held");
			assertEquals(
				[ended, given, session.pending],
				[[[true, verdict]], verdict === "result-expired" ? [] : [true], []],
			);
		} finally {
			stop();
			await session.close();
		}
	});
}
