// A command that opens another conversation drops what is typed on this one,
// so the composer asks first. One that stays here asks nothing.
import { commandIn, movesPage } from "../../../../web/ui/state/commands/commands.ts";
import type { Conv } from "../../../../web/ui/state/chat/conversation.ts";
import { assertEquals } from "../../../support/assert.ts";
import { initializeApplication } from "../../../support/application.ts";

await initializeApplication();

Deno.test("a command asks first exactly when it opens another conversation", () => {
	const room = { type: "room", id: "general", policy: { visibility: "listed" } } as Conv;
	const secret = { type: "room", id: "general", policy: { visibility: "secret" } } as Conv;
	const direct = { type: "dm", id: "Bob" } as Conv;
	const directory = { type: "directory", id: "local" } as Conv;
	const cases: readonly [string, Conv | null, boolean][] = [
		["/join design", room, true],
		["/join #general", room, false],
		["/join general", secret, true],
		["/join", room, false],
		["/msg bob", room, true],
		["/msg @bob", direct, false],
		["/msg ann", direct, true],
		["/msg", room, false],
		["/leave", directory, true],
		["/leave", room, false],
		["/help", room, false],
		["join design", room, false],
		["/msg bob", null, true],
	];
	for (const [text, conv, asks] of cases) {
		assertEquals(movesPage(text, conv), asks, `${text} in ${conv?.type ?? "no conversation"}`);
	}
	for (const name of ["join", "msg", "leave"]) {
		for (const alias of commandIn(`/${name}`)?.command.aliases ?? []) {
			assertEquals(movesPage(`/${alias} else`, directory), true, `/${alias} asks as /${name} does`);
		}
	}
});
