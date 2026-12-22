// A command can wait behind a send while the reader opens another conversation.
// It acts, and answers, in the one it was typed in.
import { assert, assertEquals } from "../../assert.ts";
import { fixture, store, tick } from "./fixture.ts";
import { managedCommandPowers } from "../../../web/ui/session/managed/commands.ts";
import { managedRoomActions } from "../../../web/ui/session/managed/rooms.ts";
import type { RoomIntent } from "../../../web/ui/session/managed/model.ts";
import { dirId } from "../../../web/ui/directory.ts";
import { snapshot } from "../../support/managed_viewer.ts";

/** Two joined rooms on their own directories, and what commands did there. */
function twoRooms() {
	const ran: string[][] = [];
	const f = fixture();
	const { projection } = f.page;
	const other = dirId("other");
	store.openDir(projection, other, "other");
	const elsewhere = store.ensureRoom(projection, other, "elsewhere", { persistId: "elsewhere" });
	store.setRoomMembership(projection, elsewhere.key, "joined", "");
	const current = snapshot();
	const held = (id: string, directory: string): RoomIntent => ({
		kind: "room",
		id,
		directory,
		name: id,
		access: null,
		control: null,
		reconnect: "manual",
		standing: null,
		draft: "",
		subject: "subject",
	});
	current.intent.conversations.push(held("first", "directory"), held("elsewhere", "other"));
	Object.assign(f.session, { current });
	Object.assign(f.session.actions, {
		run: (verb: string, args: string[]) => Promise.resolve(void ran.push([verb, ...args])),
	});
	f.commanding((conv) =>
		managedCommandPowers(
			conv,
			f.page,
			{
				setTheme() {},
				showRoster: () => ran.push(["showRoster"]),
				aboutConversation: () => ran.push(["aboutConversation"]),
			},
			f.session,
			managedRoomActions(f.page, f.session),
			(id, name) => Promise.resolve(void ran.push(["join", id, name])),
			() => Promise.resolve(),
			(peer, id) => {
				ran.push(["dm", id, peer]);
				return Promise.resolve("");
			},
			() => Promise.reject(new Error("no link is entered")),
		)
	);
	return { ...f, ran, elsewhere };
}

const COMMANDS: Record<string, string[][]> = {
	"/leave": [["leaveConversation", "first"]],
	"/subject new words": [["setRoomSubject", "first", "new words"]],
	"/away lunch": [["setEffectiveStanding", "first", "lunch"]],
	"/join garden": [["join", "directory", "garden"]],
	"/msg bob": [["dm", "directory", "bob"]],
	"/members": [],
};
for (const [text, expected] of Object.entries(COMMANDS)) {
	for (const wait of ["a send", "its draft"] as const) {
		Deno.test(`${text} acts where it was typed when it waits for ${wait} and the reader moves on`, async () => {
			const f = twoRooms();
			try {
				const written = Promise.withResolvers<void>();
				if (wait === "a send") {
					f.actions.setDraft("a slow line");
					f.actions.send();
					await tick();
				} else f.session.drafts.flush = () => written.promise;
				f.actions.setDraft(text);
				f.actions.send();
				await tick();
				assertEquals(f.ran, [], "it waits");
				store.switchTo(f.page.projection, f.elsewhere.key);
				f.completion.resolve();
				written.resolve();
				await tick();
				assertEquals(f.ran, expected);
			} finally {
				f.close();
			}
		});
	}
}

Deno.test("leaving by command asks on the card while the conversation holds a line not sent", async () => {
	const f = twoRooms();
	try {
		const { projection } = f.page;
		store.deliver(projection, f.first.key, {
			...store.chatItem(projection, "ada", "not sent", true, "failed"),
			unsent: { draft: store.activeDraft(projection), submitted: { kind: "send" } as never },
		});
		f.actions.setDraft("/leave");
		f.actions.send();
		await tick();
		assertEquals(f.ran, [["aboutConversation"]]);
	} finally {
		f.close();
	}
});

Deno.test("a command refused at once says so where it was typed", async () => {
	const f = twoRooms();
	try {
		const written = Promise.withResolvers<void>();
		f.session.drafts.flush = () => written.promise;
		f.actions.setDraft("/whois nobody");
		f.actions.send();
		await tick();
		store.switchTo(f.page.projection, f.elsewhere.key);
		written.resolve();
		await tick();
		const said = (key: string) =>
			store.historyOf(f.page.projection, key).filter((item) => item.kind === "sys").length;
		assertEquals([said(f.first.key), said(f.elsewhere.key)], [1, 0]);
		assert(store.draftFor(f.page.projection, f.first.key).text === "/whois nobody", "its text comes back there");
	} finally {
		f.close();
	}
});
