// A draft the session never took is this page's alone, so a conversation closed
// from another tab, or access that is withdrawn, says that the words went with
// it. A pause that ends gives them back, so it says nothing of them.
import { assertEquals } from "../../../support/assert.ts";
import { unsentGone, unsentGoneInPause, unsentGoneWithAccess } from "../../../../lib/text/conversation.ts";
import { snapshot, viewer } from "../../../support/viewer.ts";
import { room } from "./fixture.ts";

const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { StateWriter } = await import("../../../../web/ui/session/state_writer.ts");
const { presentationFiles } = await import("../../../../web/ui/session/lines/files.ts");

for (
	const [draft, words, status] of [
		["the session refused", "a long message", "refused"],
		["the session kept", "a long message", "committed"],
		["emptied before the session refused it", " ", "refused"],
	] as const
) {
	for (
		const how of [
			"a room closed elsewhere",
			"access that stopped",
			"access paused for a while",
			"access that stopped after a pause",
			"a room closed during a pause",
		] as const
	) {
		Deno.test(`${how} over a draft ${draft}`, async () => {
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
			const tab = new RoomsTab();
			const files = presentationFiles(tab.store);
			const projection = new StateWriter(tab, session, files, () => {}, () => {});
			try {
				projection.apply();
				session.drafts.stage(row.id, words);
				const [written] = await Promise.allSettled([session.drafts.flush(row.id)]);
				assertEquals(written.status, status === "refused" ? "rejected" : "fulfilled");
				const paused = how.includes("pause");
				if (how !== "a room closed elsewhere") {
					Object.defineProperties(session, {
						current: { value: null, configurable: true },
						freshness: { value: "unavailable", configurable: true },
						access: { value: { status: paused ? "paused" : "revoked" }, configurable: true },
					});
				} else {
					current = {
						...current,
						revision: "99",
						intent: { ...current.intent, conversations: [], active: null },
					};
					await session.readNow();
				}
				projection.apply();
				const { convs, toasts } = tab.store.get();
				assertEquals(convs.size, 0);
				const gone = how === "access that stopped" ? unsentGoneWithAccess : unsentGone("#garden");
				const lost = status === "refused" && words.trim() !== "";
				assertEquals(toasts.map((notice) => notice.text), lost && !paused ? [gone] : []);
				const nothingLeft = (said: string) => {
					projection.apply();
					projection.apply();
					assertEquals(tab.store.get().toasts.map((notice) => notice.text), lost ? [said] : []);
					assertEquals(session.drafts.reloadLoses, false, "words already gone hold a reload");
				};
				if (how === "access that stopped after a pause") {
					Object.defineProperty(session, "access", { value: { status: "revoked" }, configurable: true });
					return nothingLeft(unsentGoneWithAccess);
				}
				if (how === "access that stopped") return nothingLeft(gone);
				if (!paused) return;
				for (const name of ["current", "freshness", "access"]) Reflect.deleteProperty(session, name);
				if (how === "a room closed during a pause") {
					current = {
						...current,
						revision: "99",
						intent: { ...current.intent, conversations: [], active: null },
					};
					await session.readNow();
					return nothingLeft(unsentGoneInPause);
				}
				if (status === "committed") {
					current = {
						...current,
						revision: "99",
						intent: { ...current.intent, conversations: [{ ...row, draft: words }] },
					};
					await session.readNow();
				}
				projection.apply();
				const [back] = tab.store.get().convs.keys();
				assertEquals(
					tab.store.get().drafts.get(back)?.text ?? "",
					words,
					"a pause that ends brings it back",
				);
			} finally {
				files.close();
				await session.close();
			}
		});
	}
}
