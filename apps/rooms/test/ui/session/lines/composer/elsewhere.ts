// A command can wait behind a send while the reader opens another conversation.
// It acts, and answers, in the one it was typed in.
import { dirId } from "../../../../../web/ui/rust/directory_id.ts";
import { assert, assertEquals } from "../../../../support/assert.ts";
import { fixture, settled, state, tick } from "./fixture.ts";
import { commandPowers } from "../../../../../web/ui/session/command_powers.ts";
import { roomActs } from "../../../../../web/ui/session/rooms/rooms.ts";
import { RoomOpenings } from "../../../../../web/ui/session/rooms/openings.ts";
import { roomEntries } from "../../../../../web/ui/session/rooms/entering.ts";
import { keepsTyped } from "../../../../../web/ui/app/places.ts";
import { leaveKeepsUnsent } from "../../../../../lib/text/commands.ts";
import { heldRoom, snapshot } from "../../../../support/viewer.ts";

/** Two joined rooms on their own directories, and what commands did there. */
function twoRooms() {
	const ran: string[][] = [];
	const f = fixture();
	const { store } = f.tab;
	const other = dirId("other");
	state.openDir(store, other, "other");
	const elsewhere = state.ensureRoom(store, other, "elsewhere", { persistId: "elsewhere" });
	state.setRoomMembership(store, elsewhere.key, { state: "joined" });
	const current = snapshot();
	const subject = { subject: "subject" };
	current.intent.conversations.push(
		heldRoom(subject),
		heldRoom({ ...subject, id: "elsewhere", name: "elsewhere", directory: "other" }),
	);
	Object.assign(f.session, { current });
	Object.assign(f.session.requests, {
		run: (verb: string, args: string[]) => Promise.resolve(void ran.push([verb, ...args])),
	});
	f.commanding((conv) =>
		commandPowers(
			conv,
			f.tab,
			{
				setTheme() {},
				showRoster: () => ran.push(["showRoster"]),
				aboutConversation: () => ran.push(["aboutConversation"]),
				aboutDirectory: (dir) => ran.push(["aboutDirectory", String(dir)]),
				reachFor: () => ran.push(["reachFor"]),
			},
			f.session,
			roomActs(f.tab, f.session),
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
			state.switchTo(f.tab.store, f.elsewhere.key);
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
		f.tab.unsavedForms.mark(why, true, "conversation");
		f.submit(text);
		await settled();
		assertEquals(f.ran, COMMANDS[text], "a form that stays holds nothing");
		f.ran.length = 0;
		f.tab.unsavedForms.mark(why, true, null, true);
		f.submit(text);
		await settled();
		assertEquals(f.ran, [[...asks]]);
	});
	Deno.test(`${text} leaves nothing when the send it waited for is refused and the reader has moved on`, async () => {
		using f = twoRooms();
		const { store } = f.tab;
		f.submit("not sent");
		await tick();
		f.submit(text);
		await tick();
		state.switchTo(store, f.elsewhere.key);
		f.completion.reject(new Error("refused"));
		await settled();
		assertEquals(f.ran, []);
		const said = state.historyOf(store, f.first.key).flatMap((item) => item.kind === "sys" ? [item.text] : []);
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
		const { store } = f.tab;
		f.submit("not sent");
		await tick();
		f.submit(text);
		await tick();
		if (card === "conversation") state.openConversationCard(store);
		else if (card === "Settings") state.openLayer(store, { kind: "settings" });
		else if (card === "Help") state.openLayer(store, { kind: "help" });
		else state.openLayer(store, { kind: "member", about: { conv: f.first.key, name: "bob" } });
		f.completion.reject(new Error("refused"));
		await settled();
		assertEquals(f.ran, []);
		const said = state.historyOf(store, f.first.key).flatMap((item) => item.kind === "sys" ? [item.text] : []);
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
	state.switchTo(f.tab.store, f.elsewhere.key);
	written.resolve();
	await tick();
	const said = (key: string) => state.historyOf(f.tab.store, key).filter((item) => item.kind === "sys").length;
	assertEquals([said(f.first.key), said(f.elsewhere.key)], [1, 0]);
	assert(state.draftFor(f.tab.store, f.first.key).text === "/whois nobody", "its text comes back there");
});

for (
	const meanwhile of ["waited", "typed", "typed elsewhere", "went elsewhere", "began a form", "sent another"] as const
) {
	Deno.test(`/join waiting behind a send, for a reader who ${meanwhile}`, async () => {
		using f = twoRooms();
		const { store, unsavedForms } = f.tab;
		f.session.current!.intent.conversations.push(
			heldRoom({ id: "garden", name: "garden", access: "held", reconnect: "requested" }),
			heldRoom({ id: "orchard", name: "orchard", access: "held", reconnect: "requested" }),
		);
		const moved: string[] = [];
		Object.assign(f.session, {
			navigation: {
				selectAfterCommit: (id: string) => {
					moved.push(id);
					state.switchTo(store, f.elsewhere.key);
					return Promise.resolve();
				},
			},
		});
		f.session.requests.retryMembership = () => Promise.resolve();
		const openings = new RoomOpenings(f.session);
		openings.keepsPage = () => keepsTyped(f.tab);
		Object.assign(f.session, { openings });
		const { pick, enterByLink } = roomEntries(store, f.session);
		const browser = { setTheme() {}, showRoster() {}, aboutConversation() {}, aboutDirectory() {}, reachFor() {} };
		const rooms = roomActs(f.tab, f.session);
		f.commanding((conv, keepsPage) =>
			commandPowers(
				conv,
				f.tab,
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
			state.switchTo(store, f.elsewhere.key);
			if (meanwhile === "typed elsewhere") f.actions.setDraft("half a mess");
		}
		if (meanwhile === "began a form") unsavedForms.mark(Symbol("away"), true, null, true);
		f.completion.resolve();
		await settled();
		await tick();
		assertEquals(moved, meanwhile === "waited" || meanwhile === "went elsewhere" ? ["garden"] : []);
	});
}
