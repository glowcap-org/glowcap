// A draft write whose result expired went through, so the draft counts as
// written: the press it clears ahead of goes on, and nothing writes it again.
import { assertEquals } from "../../assert.ts";
import { snapshot, viewer } from "../../support/managed_viewer.ts";
import { fakeHandle } from "../../support/managed_link.ts";
import { type ManagedOperation, ResultExpired } from "../../../web/ui/session/managed/operation.ts";

for (const where of ["its result read", "the session's verdict"] as const) {
	Deno.test(`a draft write whose result expired at ${where} is written`, async () => {
		const accepted = snapshot();
		accepted.intent.conversations.push({
			kind: "direct",
			id: "dm",
			directory: "dir",
			peer: "bo",
			access: null,
			closed: false,
			draft: "typed",
		});
		const session = viewer({ snapshot: () => Promise.resolve(accepted) });
		await session.readNow();
		const written: string[] = [];
		session.command = (_name, args = []) => {
			written.push(args[1]);
			return Promise.resolve(fakeHandle<ManagedOperation>({ result: () => Promise.reject(new ResultExpired()) }));
		};
		session.finish = () => {};
		if (where === "the session's verdict") {
			session.execute = async (_id, prepare) => {
				await prepare();
				throw new ResultExpired();
			};
		}
		session.drafts.stage("dm", "");
		const flushed = await session.drafts.flush("dm").then(() => null, (error: unknown) => error);
		assertEquals([flushed, written, session.drafts.failure("dm")], [null, [""], undefined]);
		await session.close();
	});
}
