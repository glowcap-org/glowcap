// Whether a change went through is read from the room's lines the page shows
// when it is decided, so a copy that replayed before the session handed back
// the change's receipt counts.
import "../../support/match_media.ts";
import { assertEquals } from "../../assert.ts";
import { linkedWorkspace } from "../../support/managed_link.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import { room } from "../managed_projection/fixture.ts";
import { actVerdicts, type EndedSaid, openChanges } from "../../../web/ui/session/managed/open_changes.ts";

const store = await import("../../../web/ui/store.ts");
const { RoomsPage } = await import("../../../web/ui/page.ts");
const { ManagedProjection } = await import("../../../web/ui/session/managed/projection.ts");
const { presentationFiles } = await import("../../../web/ui/session/managed/files.ts");
const { composerWords } = await import("../../../web/ui/session/managed/composer_words.ts");

Deno.test("a send whose copy replayed before its receipt came back went through, and gives no words back", async () => {
	const accepted = snapshot();
	accepted.intent.conversations.push({ ...room(), draft: "" });
	const { workspace } = linkedWorkspace("reloaded", [], {
		snapshot: () => Promise.resolve(accepted),
		effects: () =>
			Promise.resolve([{ operation: "reloaded", status: "unknown", resumable: false, released: false }]),
		recoverEffect: () =>
			Promise.resolve({
				result: () => Promise.reject(new Error("observation remains held")),
				status: () => Promise.resolve("failed"),
				originalIntent: () => ["reloaded", 1, "say", [room().id, "went through"]],
				release: () => Promise.resolve("released"),
				free() {},
			}),
	});
	const session = viewer(workspace);
	await session.readNow();
	const page = new RoomsPage();
	const files = presentationFiles(page.projection, () => null);
	const projection = new ManagedProjection(page, session, files, () => {}, () => {});
	const stop = projection.bind();
	projection.apply();
	composerWords(page.projection, session, () => false);
	const said: [string, EndedSaid][] = [];
	const card = actVerdicts(session.effects, (id, ended) => said.push([id, ended]));
	try {
		// The reloaded page replays the room's copy before the session hands
		// back the receipt.
		projection.activity({
			cursor: "1",
			event: {
				at: 1,
				target: { kind: "room", id: room().id },
				notice: {
					kind: "line",
					from: "ada",
					text: "went through",
					marker: { id: 4, change: "said" },
					metadata: { operation: "reloaded" },
				},
			},
		}, true);
		await session.start();
		const rows = openChanges(session, [{
			operation: "reloaded",
			status: "failed",
			resumable: false,
			released: false,
		}]);
		card.show(rows.map((row) => [row.id, "A change"]), (words) => words.text);
		await card.run("reloaded", "A change", () => session.releaseOperation("reloaded").then(() => {}));
		const shown = store.convByPersistId(page.projection, room().id);
		assertEquals(
			[
				rows.map((row) => row.ending),
				said.map(([id, ended]) => [id, ended.committed]),
				shown == null ? null : store.draftFor(page.projection, store.draftKey(shown.key)).text,
			],
			[["result-expired"], [["reloaded", true]], ""],
			"the card says it went through, and no words come back",
		);
	} finally {
		card.stop();
		stop();
		files.close();
		await session.close();
	}
});
