// A command can wait behind a send while the reader opens another conversation.
// It acts, and answers, in the one it was typed in.
import { assert, assertEquals } from "../../assert.ts";
import { fixture, settled, store, tick } from "./fixture.ts";
import { managedCommandPowers } from "../../../web/ui/session/managed/commands.ts";
import { managedRoomActions } from "../../../web/ui/session/managed/rooms/rooms.ts";
import { ManagedOpenings } from "../../../web/ui/session/managed/rooms/openings.ts";
import { roomEntries } from "../../../web/ui/session/managed/rooms/entering.ts";
import { keepsTyped } from "../../../web/ui/page/page_navigation.ts";
import { leaveKeepsUnsent } from "../../../lib/text/commands.ts";
import { dirId } from "../../../web/ui/rooms/directory.ts";
import { heldRoom, snapshot } from "../../support/managed_viewer.ts";

/** Two joined rooms on their own directories, and what commands did there. */
function twoRooms() {
	const ran: string[][] = [];
	const f = fixture();
	const { projection } = f.page;
	const other = dirId("other");
	store.openDir(projection, other, "other");
	const elsewhere = store.ensureRoom(projection, other, "elsewhere", { persistId: "elsewhere" });
	store.setRoomMembership(projection, elsewhere.key, { state: "joined" });
	const current = snapshot();
	const subject = { subject: "subject" };
	current.intent.conversations.push(
		heldRoom(subject),
		heldRoom({ ...subject, id: "elsewhere", name: "elsewhere", directory: "other" }),
	);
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
				aboutDirectory: (dir) => ran.push(["aboutDirectory", String(dir)]),
				reachFor: () => ran.push(["reachFor"]),
			},
			f.session,
			managedRoomActions(f.page, f.session),
			(id, name) => Promise.resolve(void ran.push(["join", id, name])),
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
	"/quit": [["leaveDirectory", "directory"]],
	"/subject new words": [["setRoomSubject", "first", "new words"]],
	"/away lunch": [["setEffectiveStanding", "first", "lunch"]],
	"/join garden": [["join", "directory", "garden"]],
	"/msg bob": [["dm", "directory", "bob"]],
	"/members": [],
};
for (const [text, expected] of Object.entries(COMMANDS)) {
	for (const wait of ["a send", "its draft"] as const) {
		Deno.test(`${text} acts where it was typed when it waits for ${wait} and the reader moves on`, async () => {
			using f = twoRooms();
			const written = Promise.withResolvers<void>();
			if (wait === "a send") {
				f.submit("a slow line");
				await tick();
			} else f.session.drafts.flush = () => written.promise;
			f.submit(text);
			await tick();
			assertEquals(f.ran, [], "it waits");
			store.switchTo(f.page.projection, f.elsewhere.key);
			f.completion.resolve();
			written.resolve();
			await tick();
			assertEquals(f.ran, expected);
		});
	}
}

for (
	const [text, asks, what] of [["/leave", ["aboutConversation"], "#first"], [
		"/quit",
		["aboutDirectory", "directory"],
		"directory",
	]] as const
) {
	Deno.test(`${text} asks on the card before it drops a line not sent`, async () => {
		using f = twoRooms();
		f.submit("not sent");
		f.actions.setDraft("typed since");
		f.completion.reject(new Error("refused"));
		await settled();
		f.submit(text);
		await settled();
		assertEquals(f.ran, [[...asks]]);
	});
	Deno.test(`${text} asks on the card before it drops a form typed on the page`, async () => {
		using f = twoRooms();
		const why = Symbol("why");
		f.page.unsavedForms.mark(why, true, "conversation");
		f.submit(text);
		await settled();
		assertEquals(f.ran, COMMANDS[text], "a form that stays holds nothing");
		f.ran.length = 0;
		f.page.unsavedForms.mark(why, true, null, true);
		f.submit(text);
		await settled();
		assertEquals(f.ran, [[...asks]]);
	});
	Deno.test(`${text} leaves nothing when the send it waited for is refused and the reader has moved on`, async () => {
		using f = twoRooms();
		const { projection } = f.page;
		f.submit("not sent");
		await tick();
		f.submit(text);
		await tick();
		store.switchTo(projection, f.elsewhere.key);
		f.completion.reject(new Error("refused"));
		await settled();
		assertEquals(f.ran, []);
		const said = store.historyOf(projection, f.first.key).flatMap((item) => item.kind === "sys" ? [item.text] : []);
		assert(said.length === 1 && said[0].includes(leaveKeepsUnsent(what)), `it says ${JSON.stringify(said)}`);
	});
}

for (
	const [text, card] of [["/details", "conversation"], ["/leave", "conversation"], ["/leave", "member"], [
		"/details",
		"Settings",
	], ["/leave", "Help"]] as const
) {
	Deno.test(`${text} that waited does not take the place of an open ${card} card`, async () => {
		using f = twoRooms();
		const { projection } = f.page;
		f.submit("not sent");
		await tick();
		f.submit(text);
		await tick();
		if (card === "conversation") store.openConversationCard(projection);
		else if (card === "Settings") store.openLayer(projection, { kind: "settings" });
		else if (card === "Help") store.openLayer(projection, { kind: "help" });
		else store.openLayer(projection, { kind: "member", about: { conv: f.first.key, name: "bob" } });
		f.completion.reject(new Error("refused"));
		await settled();
		assertEquals(f.ran, []);
		const said = store.historyOf(projection, f.first.key).flatMap((item) => item.kind === "sys" ? [item.text] : []);
		assertEquals(said.length, text === "/leave" ? 1 : 0);
		if (text === "/leave") assert(said[0].includes(leaveKeepsUnsent("#first")), said[0]);
	});
}

Deno.test("a command refused at once says so where it was typed", async () => {
	using f = twoRooms();
	const written = Promise.withResolvers<void>();
	f.session.drafts.flush = () => written.promise;
	f.submit("/whois nobody");
	await tick();
	store.switchTo(f.page.projection, f.elsewhere.key);
	written.resolve();
	await tick();
	const said = (key: string) => store.historyOf(f.page.projection, key).filter((item) => item.kind === "sys").length;
	assertEquals([said(f.first.key), said(f.elsewhere.key)], [1, 0]);
	assert(store.draftFor(f.page.projection, f.first.key).text === "/whois nobody", "its text comes back there");
});

for (
	const meanwhile of ["waited", "typed", "typed elsewhere", "went elsewhere", "began a form", "sent another"] as const
) {
	Deno.test(`/join waiting behind a send, for a reader who ${meanwhile}`, async () => {
		using f = twoRooms();
		const { projection, unsavedForms } = f.page;
		f.session.current!.intent.conversations.push(
			heldRoom({ id: "garden", name: "garden", access: "held", reconnect: "requested" }),
			heldRoom({ id: "orchard", name: "orchard", access: "held", reconnect: "requested" }),
		);
		const moved: string[] = [];
		Object.assign(f.session, {
			navigation: {
				selectAfterCommit: (id: string) => {
					moved.push(id);
					store.switchTo(projection, f.elsewhere.key);
					return Promise.resolve();
				},
			},
		});
		f.session.actions.retryMembership = () => Promise.resolve();
		const openings = new ManagedOpenings(f.session);
		openings.keepsPage = () => keepsTyped(f.page);
		Object.assign(f.session, { openings });
		const { pick, enterByLink } = roomEntries(projection, f.session);
		const browser = { setTheme() {}, showRoster() {}, aboutConversation() {}, aboutDirectory() {}, reachFor() {} };
		const rooms = managedRoomActions(f.page, f.session);
		f.commanding((conv, keepsPage) =>
			managedCommandPowers(
				conv,
				f.page,
				browser,
				f.session,
				rooms,
				pick,
				() => Promise.resolve(""),
				enterByLink,
				keepsPage,
			)
		);
		if (meanwhile === "sent another") {
			f.submit("/join garden");
			f.submit("/join orchard");
			await settled();
			await tick();
			return assertEquals(moved, ["garden", "orchard"]);
		}
		f.submit("a slow line");
		await tick();
		f.submit("/join garden");
		await tick();
		if (meanwhile === "typed") f.actions.setDraft("half a mess");
		if (meanwhile === "typed elsewhere" || meanwhile === "went elsewhere") {
			store.switchTo(projection, f.elsewhere.key);
			if (meanwhile === "typed elsewhere") f.actions.setDraft("half a mess");
		}
		if (meanwhile === "began a form") unsavedForms.mark(Symbol("away"), true, null, true);
		f.completion.resolve();
		await settled();
		await tick();
		assertEquals(moved, meanwhile === "waited" || meanwhile === "went elsewhere" ? ["garden"] : []);
	});
}
