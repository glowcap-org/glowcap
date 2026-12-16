// Every way an edit ends shows the conversation's saved message in the box
// again, which the session keeps for this tab and every other, with the files
// it held when the edit began.
import { assertEquals } from "../../assert.ts";
import { verdictRefusal } from "../../../web/ui/session/managed/effects_link.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { fixture, store, tick } from "./fixture.ts";

for (const ending of ["cancelled", "sent", "copy arrived", "expired"] as const) {
	Deno.test(`an edit ${ending} shows the saved message the session keeps, with its files`, async () => {
		const f = fixture();
		const file = new File(["bytes"], "saved.txt", { type: "text/plain" });
		try {
			const projection = f.page.projection;
			f.actions.setDraft("my message");
			store.addDraftFiles(projection, [file]);
			const original = store.chatItem(projection, "ada", "caption", true);
			store.deliver(projection, f.first.key, { ...original, lineId: 7, held: true });
			store.startChange(projection, original.id, "new caption");
			assertEquals(store.activeDraft(projection).files, [], "the edit holds only its own files");
			if (ending === "cancelled") f.actions.cancelChange();
			else {
				if (ending === "sent") f.completion.resolve();
				else {
					f.executing((id) => {
						Object.defineProperty(f.session, "pending", { configurable: true, value: [] });
						const verdict = ending === "expired" ? "result-expired" : "receipt-lost";
						store.endChange(
							projection,
							id,
							verdict === "result-expired"
								? { committed: true }
								: { committed: false, refusal: refusalText(verdictRefusal(verdict)) },
						);
						return Promise.reject(verdictRefusal(verdict));
					});
				}
				f.actions.send();
				await tick();
				if (ending === "copy arrived") {
					store.updateItem(projection, f.first.key, original.id, { text: "new caption", edited: true });
				}
			}
			const draft = store.activeDraft(projection);
			assertEquals(
				[draft.text, draft.files, draft.changing, f.drafts],
				["my message", [file], undefined, [[f.first.persistId, "my message"]]],
				"the box shows what the session keeps for every tab",
			);
		} finally {
			f.close();
		}
	});
}
