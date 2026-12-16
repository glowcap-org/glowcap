// A change of a line the session refused before it went out says the session's
// own reason on that line, once.
import "../../support/match_media.ts";
import { assertEquals } from "../../assert.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import { settle } from "../../support/wait.ts";
import { room } from "../managed_projection/fixture.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { UnsentEffectError } from "../../../web/ui/session/managed/operation.ts";

const store = await import("../../../web/ui/store.ts");
const { RoomsPage } = await import("../../../web/ui/page.ts");
const { editLine } = await import("../../../web/ui/session/managed/edit.ts");
const { withdrawLine } = await import("../../../web/ui/session/managed/withdraw.ts");
const { ManagedProjection } = await import("../../../web/ui/session/managed/projection.ts");
const { presentationFiles } = await import("../../../web/ui/session/managed/files.ts");

const REASON = "The room no longer lets you change this message.";

for (const change of ["edit", "take-back"] as const) {
	Deno.test(`an ${change} the session refused before it went out shows the session's reason`, async () => {
		const accepted = snapshot();
		accepted.intent.conversations.push(room());
		const session = viewer({
			snapshot: () => Promise.resolve(accepted),
			prepareCommand: () =>
				Promise.resolve({
					submit: () => Promise.resolve({ status: "pending" }),
					status: () => Promise.resolve("unsent"),
					result: () => Promise.resolve({ observationFailure: REASON, knownAbsent: true }),
					originalIntent: () => null,
					release: () => Promise.resolve("released"),
					free() {},
				}),
		});
		await session.readNow();
		const page = new RoomsPage();
		// The page shows the session and hears how each change ended, as it does in the app.
		const files = presentationFiles(page.projection, () => null);
		const projection = new ManagedProjection(page, session, files, () => {}, () => {});
		const stop = projection.bind();
		projection.apply();
		const garden = [...page.projection.get().convs.values()].find((row) => row.type === "room");
		if (garden == null) throw new Error("the room is shown");
		const line = store.chatItem(page.projection, "ada", "before", true);
		store.deliver(page.projection, garden.key, { ...line, lineId: 7, held: true });
		try {
			if (change === "edit") await editLine(page, session, garden.key, line.id, "after");
			else await withdrawLine(page, session, garden.key, line.id);
			await settle();
			const shown = store.historyOf(page.projection, garden.key).find((item) => item.id === line.id);
			assertEquals(
				shown?.kind === "chat" && (change === "edit" ? shown.editFailure : shown.withdrawalFailure),
				refusalText(new UnsentEffectError(REASON, null)),
			);
		} finally {
			stop();
			files.close();
			await session.close();
		}
	});
}
