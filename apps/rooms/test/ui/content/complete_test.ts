// The composer's inline-completion rules, held where they are pure: which
// caret positions raise which trigger, how candidates rank, and what
// accepting one leaves in the draft. The browser proof drives the widget.
// This file pins the grammar the widget trusts.

import {
	acceptCompletion,
	commandArgTrigger,
	completeCandidates,
	composerCandidates,
	nickSource,
	roomSource,
	triggerAt,
} from "../../../web/ui/content/complete.ts";
import { EMOJI_TABLE } from "../../../web/ui/content/emoji.ts";
import "../../support/browser_application.ts";
import { ROOM_MENTIONS } from "../../../lib/generated/application_data.ts";
import { PICKER, ROOM_MENTIONS_OFFERED, substituteEmoji } from "../../../web/ui/content/text.ts";
import { lineMentions } from "../../../web/ui/content/markdown.ts";
import { actionIn, commandIn, noticeIn } from "../../../web/ui/state/commands/commands.ts";
import { held, known } from "../../../web/ui/state/commands/catalog.ts";
import type { Conv } from "../../../web/ui/state/chat/conversation.ts";
import type { RoomInfo } from "../../../lib/directory_publications.ts";
import { assert, assertEquals } from "../../support/assert.ts";
import { fail } from "../../support/fail.ts";
import { listedCommands } from "../../../web/ui/live/thread/commands.ts";

const SOURCES = { nicks: ["alice", "alicia", "bob"], rooms: ["lobby", "logs", "dev"], here: "room" as const };

Deno.test("a sigil triggers only at the start of the token under the caret", () => {
	assertEquals(triggerAt("@al", 3), { kind: "nick", start: 0, query: "al" });
	assertEquals(triggerAt("hey @al", 7), { kind: "nick", start: 4, query: "al" });
	assertEquals(triggerAt("#lo", 3), { kind: "room", start: 0, query: "lo" });
	// A sigil inside a token is plain text: addresses and clock times stay quiet.
	assertEquals(triggerAt("mail@host", 9), null);
	assertEquals(triggerAt("10:30", 5), null);
	// The caret has to sit in the token, not before it.
	assertEquals(triggerAt("@al done", 8), null);
});

Deno.test("IRC nickname punctuation stays completable", () => {
	assertEquals(triggerAt("@some[n", 7), { kind: "nick", start: 0, query: "some[n" });
	assertEquals(triggerAt("say @a\\`^", 9), { kind: "nick", start: 4, query: "a\\`^" });
});

Deno.test("completion starts with the first useful character", () => {
	assertEquals(triggerAt(":f", 2), { kind: "emoji", start: 0, query: "f" });
	assertEquals(triggerAt(":fi", 3), { kind: "emoji", start: 0, query: "fi" });
	// `:)` and a colon at a clause end never pop the list.
	assertEquals(triggerAt(":)", 2), null);
	assertEquals(triggerAt("note: done", 5), null);
});

Deno.test("slash commands are discoverable and have one parser", () => {
	const trigger = triggerAt("/", 1);
	assertEquals(trigger, { kind: "command", start: 0, query: "" });
	// The rule rather than the roster, because the roster is meant to grow. Every
	// command offered has to be one that exists: completion and the runner read
	// one registry, so being suggested something that then says "no such command"
	// is not a thing that can happen, and this is what says so.
	const offered = completeCandidates(trigger!, SOURCES);
	if (offered.length === 0) fail("a bare slash offered no commands at all");
	for (const candidate of offered) {
		const name = candidate.insert.trim();
		if (commandIn(name) === null) fail(`completion offered ${name}, which no command answers to`);
	}
	// A command this place cannot run is not a discovery. `/invite` belongs to a
	// room; offering it in a direct line only teaches the refusal. `/kick` waits
	// on a grant the reader cannot fetch, so naming it is the same kind of miss.
	const inADm = completeCandidates(trigger!, { ...SOURCES, here: "direct" });
	if (inADm.some((candidate) => candidate.label === "/invite")) {
		fail("a direct line offered /invite, which only a room can run");
	}
	if (inADm.some((candidate) => candidate.label === "/members")) {
		fail("a direct line offered /members, which only a room has");
	}
	const inADirectory = completeCandidates(trigger!, { ...SOURCES, here: "directory" });
	if (inADirectory.some((candidate) => candidate.label === "/me")) {
		fail("a directory offered /me, which travels in a message");
	}
	if (inADirectory.some((candidate) => candidate.label === "/invite")) {
		fail("a directory offered /invite, which only a room can run");
	}
	if (inADirectory.some((candidate) => candidate.label === "/edit")) {
		fail("a directory offered /edit, which changes a message");
	}
	if (inADirectory.every((candidate) => candidate.label !== "/help")) {
		fail("a directory omitted /help");
	}
	const askedKick = triggerAt("/kick", 5);
	const forKick = completeCandidates(askedKick!, SOURCES);
	if (forKick.some((candidate) => candidate.label === "/kick")) {
		fail("/kick was offered before any room handed it over");
	}
	const askedInvite = triggerAt("/invite", 7);
	if (completeCandidates(askedInvite!, SOURCES).every((candidate) => candidate.label !== "/invite")) {
		fail("/invite was missing in a room, where handing the room over works");
	}
	const none: ReadonlySet<string> = new Set();
	for (const here of ["room", "direct", "directory"] as const) {
		const mine = new Set(held(none, here).map((command) => command.name));
		for (const command of known()) {
			const rows = completeCandidates(
				{ kind: "command", start: 0, query: command.name },
				{ ...SOURCES, here, grants: none },
			);
			const offered = rows.some((row) => row.label === `/${command.name}`);
			if (offered !== mine.has(command.name)) {
				fail(
					`/${command.name} in a ${here}: completion ${offered ? "offered" : "hid"} it, held() ${
						mine.has(command.name) ? "includes" : "omits"
					} it`,
				);
			}
		}
	}
	assertEquals(actionIn("/me waves"), "waves");
	// A notice travels the same way and is read back the same way, but it is not
	// an action: it keeps its author and gives up the notification instead.
	assertEquals(noticeIn("/notice the build is green"), "the build is green");
	assertEquals(actionIn("/notice the build is green"), null, "a notice is not an action");
	assertEquals(noticeIn("/me waves"), null, "an action is not a notice");
	assertEquals(noticeIn("nothing special"), null, "an ordinary line is not a notice");
	// Written with nothing to say it is not one, the same as `/me`.
	assertEquals(noticeIn("/notice"), null);
	assertEquals(actionIn("/ME   waves hello"), "waves hello");
	// Written with no action, `/me` is not one: the composer says how to use it
	// and nothing travels.
	assertEquals(actionIn("/me"), null);
	// A line that opens with a slash and names no command anybody knows is
	// ordinary text, somebody talking about /etc/hosts is not giving an order.
	assertEquals(actionIn("/unknown stays text"), null);
	// A command that is not the kind that travels is not an action either, even
	// though it is a command: /help acts on this window and says nothing here.
	assertEquals(actionIn("/help"), null);
	assertEquals(actionIn("/details"), null);
});

Deno.test("the list gives Enter back once a whole command needs nothing more", () => {
	// Enter is the send key. The list borrows it while it still has something to
	// offer and hands it back when it does not, so `/delete` typed out and sent
	// withdraws a line instead of returning `/delete ` to the composer, which
	// would look exactly like a key that does nothing.
	const only = (query: string) => {
		const rows = completeCandidates({ kind: "command", start: 0, query }, SOURCES);
		const row = rows.find((candidate) => candidate.insert.trim() === `/${query}`) ?? rows[0];
		if (row === undefined) fail(`nothing was offered for /${query}`);
		return row;
	};
	assertEquals(only("delete").keepsEnter, false, "a whole command that needs nothing");
	assertEquals(only("link").keepsEnter, false, "bare /link is this room and needs nothing");
	// Half typed, the row is still completing the name.
	assertEquals(only("del").keepsEnter, true, "a name still being written");
	// Written out but wanting words after it: accepting leaves the reader at the
	// argument, which is where they were going.
	assertEquals(only("edit").keepsEnter, true, "a whole command that needs an argument");
	// A name is a word inside a sentence, so its row keeps Enter even complete.
	const alice = completeCandidates({ kind: "nick", start: 0, query: "alice" }, SOURCES)[0];
	assertEquals(alice.keepsEnter, true, "a mention written out in full");
});

Deno.test("an empty name query offers the people first, then the room itself", () => {
	const all = completeCandidates({ kind: "nick", start: 0, query: "" }, SOURCES);
	// Reaching for somebody is what `@` nearly always means, so the members come
	// first and alphabetically. The room-wide names follow rather than taking the
	// top of a list this short.
	assertEquals(all.slice(0, 3).map((c) => c.label), ["alice", "alicia", "bob"]);
	const wide = all.slice(3);
	if (wide.length === 0) fail("reaching the whole room was not offered at all");
	for (const candidate of wide) {
		// Said beside the name rather than inside it: the name is what a reader is
		// choosing and never gives up room, and what it reaches is the half that
		// explains it.
		if (candidate.hint !== "everyone in this room") {
			fail(`a name ranked behind the members is not a room-wide one: ${JSON.stringify(candidate)}`);
		}
	}
});

Deno.test("typing toward a room-wide name brings it straight up", () => {
	const here = completeCandidates({ kind: "nick", start: 0, query: "her" }, SOURCES);
	if (here[0]?.insert !== "@here ") {
		fail(`typing @her offered ${JSON.stringify(here.map((c) => c.insert))} rather than @here first`);
	}
	const inADm = completeCandidates({ kind: "nick", start: 0, query: "her" }, {
		...SOURCES,
		nicks: ["herb"],
		here: "direct",
	});
	if (inADm.some((candidate) => candidate.insert === "@here ")) {
		fail("a direct line offered @here, which names everyone in a room");
	}
});

Deno.test("a command that names a person does not offer the room itself", () => {
	// `/invite` and `/msg` complete against reachable people, which is the
	// opposite of a mention. `here` and `room` address everyone in this
	// conversation; they are not somebody to hand the room to.
	const empty = completeCandidates({ kind: "nick", start: 0, query: "" }, {
		...SOURCES,
		targets: "reachable",
	});
	if (empty.some((candidate) => candidate.hint === "everyone in this room")) {
		fail("a person-target command offered a room-wide name");
	}
	const her = completeCandidates({ kind: "nick", start: 0, query: "her" }, {
		...SOURCES,
		nicks: ["herb"],
		targets: "reachable",
	});
	if (her.some((candidate) => candidate.insert === "@here ")) {
		fail("typing toward @here after /invite offered the room-wide name");
	}
});

Deno.test("a person-target command does not offer your own name", () => {
	const conv = { type: "room", dir: "d" } as unknown as Conv;
	const trigger = { kind: "nick" as const, start: 8, query: "" };
	const names = nickSource(trigger, conv, "reachable", "/invite @", new Set(["alice", "bo"]), "alice", new Map());
	if (names.some((name) => name.toLowerCase() === "alice")) {
		fail("/invite offered the reader's own name");
	}
	if (!names.includes("bo")) fail("/invite hid somebody else with the reader's name");
});

Deno.test("a bridge's roster attribution never leaks into a mention", () => {
	// The prefix comes from the room, so a room that declared one has foreign
	// members and a room that did not has none. Both are asserted below.
	const conv = {
		type: "room",
		dir: "d",
		bridge: { prefix: "irc/", badge: "IRC", said: "IRC only" },
	} as unknown as Conv;
	const names = nickSource(
		{ kind: "nick", start: 0, query: "" },
		conv,
		undefined,
		"@",
		new Set(),
		"bob",
		new Map([["irc/alice", { online: true, away: "" }], ["bob", { online: true, away: "" }], ["alice", {
			online: true,
			away: "",
		}]]),
	);
	assertEquals(names, ["alice", "bob"]);
	const rows = completeCandidates({ kind: "nick", start: 0, query: "ali" }, {
		...SOURCES,
		nicks: names,
	});
	assertEquals(rows.map((row) => row.insert), ["@alice "]);

	// And with no bridge behind the room, nothing is attribution: a member really
	// called `irc/alice` completes under the name they actually have.
	const plain = { type: "room", dir: "d" } as unknown as Conv;
	assertEquals(
		nickSource(
			{ kind: "nick", start: 0, query: "" },
			plain,
			undefined,
			"@",
			new Set(),
			"bob",
			new Map([["irc/alice", { online: true, away: "" }], ["bob", { online: true, away: "" }]]),
		),
		["irc/alice", "bob"],
	);
});

Deno.test("a command that keeps room members offers only other addressable, online members", () => {
	const room = { type: "room", dir: "d", membership: { state: "joining" } } as Conv;
	const online = { online: true, away: "" };
	const members = new Map([
		["Ada", online],
		["rowan", online],
		["forest", online],
		["away", { ...online, online: false }],
		["all", online],
		["irc/fern", online],
	]);
	const options = (draft: string) =>
		composerCandidates(triggerAt(draft, draft.length), null, room, draft, new Set(["guest"]), "ada", members, []);
	assertEquals(options("/mentions @FOREST @").map((row) => row.insert), ["@rowan "]);
	assertEquals(options("/mentions @rowan")[0]?.keepsEnter, false);
});

Deno.test("ordinary mentions find a room member by name or their local introduction", () => {
	const members = new Map([
		["rowan", { online: true, away: "", profile: { kind: "bot" as const, about: "Researches forests" } }],
		["forest", { online: true, away: "" }],
	]);
	const room = { type: "room", dir: "d", membership: { state: "joining" } } as Conv;
	const rows = (draft: string, conv: Conv = room) =>
		composerCandidates(triggerAt(draft, draft.length), null, conv, draft, new Set(["rowan"]), "ada", members, []);
	const choices = rows("Ask @forest");
	assertEquals(choices.map((row) => row.label), ["forest", "rowan"]);
	assertEquals(choices[1]?.hint, "Bot · Researches forests");
	assertEquals(choices[1]?.insert, "@rowan ");
	assertEquals(rows("Ask @bot").map((row) => row.label), ["rowan"]);
	assertEquals(rows("/invite @forest"), []);
	assertEquals(rows("@forest", { type: "dm", id: "rowan" } as Conv), []);
	assertEquals(rows("/invite @rowan")[0]?.hint, undefined);
});

Deno.test("every spelling of a room-wide call is understood, two are proposed", () => {
	// Liberal in what it accepts: somebody arriving from another client writes
	// the word their client taught them, and is read rather than corrected.
	for (const name of ROOM_MENTIONS) {
		if (!lineMentions("bob", `morning @${name}`, "zoe").room) fail(`@${name} did not reach a reader of the room`);
	}
	// Brief in what it proposes: a list is a recommendation, and five ways to say
	// one thing recommends nothing.
	for (const offered of ROOM_MENTIONS_OFFERED) {
		if (!ROOM_MENTIONS.includes(offered)) fail(`${offered} is proposed but not understood`);
	}
	if (ROOM_MENTIONS_OFFERED.length >= ROOM_MENTIONS.length) {
		fail("every spelling is proposed, so the list is a menu of synonyms rather than a recommendation");
	}
	// And a room-wide call reaches you whether or not you have a name yet.
	if (!lineMentions("bob", "@here anyone about?", "").room) {
		fail("a room-wide call missed a reader with no name granted");
	}
});

Deno.test("prefix matches outrank substring matches", () => {
	const rows = completeCandidates({ kind: "room", start: 0, query: "lo" }, SOURCES);
	// `lobby` and `logs` start with the query; `dev` does not match at all.
	assertEquals(rows.map((c) => c.label), ["lobby", "logs"]);
	const sub = completeCandidates({ kind: "nick", start: 0, query: "li" }, SOURCES);
	assertEquals(sub.map((c) => c.label), ["alice", "alicia"]);
});

Deno.test("emoji rank code before keywords and insert the glyph", () => {
	const rows = completeCandidates({ kind: "emoji", start: 0, query: "fire" }, SOURCES);
	assert(rows.length >= 1, "`fire` finds at least its own code");
	assertEquals(rows[0].label, ":fire:");
	assertEquals(rows[0].insert, "🔥");
	const byKeyword = completeCandidates({ kind: "emoji", start: 0, query: "approve" }, SOURCES);
	assert(byKeyword.some((c) => c.label === ":+1:"), "keywords still reach a row");
});

Deno.test("accepting replaces the trigger and lands the caret after it", () => {
	const trigger = triggerAt("hey @al how", 7);
	assert(trigger !== null, "trigger under the caret");
	const [candidate] = completeCandidates(trigger!, SOURCES);
	const next = acceptCompletion("hey @al how", trigger!, 7, candidate);
	// The insert's own trailing space folds into the one already there.
	assertEquals(next.text, "hey @alice how");
	assertEquals(next.caret, "hey @alice".length);
	const atEnd = acceptCompletion("hey @al", trigger!, 7, candidate);
	assertEquals(atEnd.text, "hey @alice ");
	assertEquals(atEnd.caret, "hey @alice ".length);
});

Deno.test("the emoji table is one authority: unique codes, picker and substitution derive", () => {
	const codes = new Set<string>();
	for (const entry of EMOJI_TABLE) {
		assert(!codes.has(entry.code), `duplicate emoji code: ${entry.code}`);
		codes.add(entry.code);
		assert(entry.glyph.length > 0 && !entry.glyph.includes("�"), `broken glyph for ${entry.code}`);
	}
	assert(PICKER.length > 0, "the tray derives a page of favourites");
	assertEquals(substituteEmoji("ship it :rocket:"), "ship it 🚀");
	assertEquals(substituteEmoji("no such :nope_nope:"), "no such :nope_nope:");
});

Deno.test("what the header claims the registry holds, the registry holds", () => {
	// The file's own first lines name examples of each kind. A name there that no
	// command answers to is the cheapest possible lie and the hardest to notice,
	// because it reads as documentation rather than as a claim, `/clear` was one
	// for a while, described in the header and absent from the list.
	const header = Deno.readTextFileSync(new URL("../../../web/ui/state/commands/commands.ts", import.meta.url)).split(
		"\n",
	)
		.filter((line) => line.startsWith("//"))
		.join("\n");
	for (const [, named] of header.matchAll(/`\/(\w+)`/g)) {
		if (commandIn(`/${named}`) === null) {
			fail(`the header names /${named}, which no command answers to`);
		}
	}
});

Deno.test("every command that names a person completes a nickname as its argument", () => {
	for (const command of ["msg", "invite", "kick", "whois", "ignore", "unignore"]) {
		const text = `/${command} al`;
		assertEquals(
			commandArgTrigger(text, text.length),
			{ kind: "nick", start: command.length + 2, query: "al", bare: true, argument: true },
			`/${command}`,
		);
		const rows = completeCandidates(commandArgTrigger(text, text.length)!, SOURCES);
		if (!rows.some((row) => row.insert === "alice ")) fail(`/${command} did not offer alice`);
	}
});

Deno.test("/link and /join complete a listed room name as their argument", () => {
	assertEquals(commandArgTrigger("/link", 5), null);
	assertEquals(commandArgTrigger("/link ", 6), null);
	assertEquals(commandArgTrigger("/link lo", 8), { kind: "room", start: 6, query: "lo", bare: true, argument: true });
	const rows = completeCandidates(commandArgTrigger("/link lo", 8)!, SOURCES);
	assertEquals(rows[0]?.insert, "lobby ");
	const accepted = acceptCompletion("/link lo", commandArgTrigger("/link lo", 8)!, 8, rows[0]!);
	assertEquals(accepted.text, "/link lobby ");
	const joinEmpty = commandArgTrigger("/join ", 6);
	assertEquals(joinEmpty, { kind: "room", start: 6, query: "", bare: true, argument: true });
	assertEquals(commandArgTrigger("/join ocapn://peer.tcp/s/swiss", 30), null);
	assertEquals(commandArgTrigger("/join #lo", 9), { kind: "room", start: 6, query: "lo", argument: true });
});

Deno.test("/link offers the listed rooms this tab is in, and /join the directory's live list", () => {
	const room = (name: string): RoomInfo => ({
		id: name,
		name,
		kind: "local",
		count: 1,
		origin: "",
		proof: "local",
		offers: "participant",
	});
	const live = new Map([["lobby", room("lobby")], ["logs", room("logs")]]);
	const linkable = ["lobby"];
	assertEquals(roomSource(commandArgTrigger("/link lo", 8), "/link lo", live, linkable), ["lobby"]);
	assertEquals(roomSource(commandArgTrigger("/link #lo", 9), "/link #lo", live, linkable), ["lobby"]);
	assertEquals(roomSource(commandArgTrigger("/join lo", 8), "/join lo", live, linkable), ["lobby", "logs"]);
	assertEquals(roomSource(triggerAt("see #lo", 7), "see #lo", live, linkable), ["lobby", "logs"]);
	assertEquals(roomSource(triggerAt("hi @al", 6), "hi @al", live, linkable), []);
});

Deno.test("a person-taking command completes its name with or without @", () => {
	assertEquals(commandArgTrigger("/kick al", 8), { kind: "nick", start: 6, query: "al", bare: true, argument: true });
	assertEquals(commandArgTrigger("/kick @al", 9), { kind: "nick", start: 6, query: "al", argument: true });
	// Bare /ignore lists, so an empty argument offers nothing to take Enter.
	assertEquals(commandArgTrigger("/ignore ", 8), null);
	assertEquals(commandArgTrigger("/msg ", 5), { kind: "nick", start: 5, query: "", bare: true, argument: true });
	const bare = completeCandidates(commandArgTrigger("/kick al", 8)!, SOURCES);
	assertEquals(bare[0]?.insert, "alice ");
	const sigil = completeCandidates(commandArgTrigger("/kick @al", 9)!, SOURCES);
	assertEquals(sigil[0]?.insert, "@alice ");
	// An ordinary sentence's @ is still a mention, not an argument.
	assertEquals(commandArgTrigger("hello @al", 9), null);
});

Deno.test("a command's argument written out in full hands Enter back", () => {
	// With `/invite @alice` written out, a row that keeps Enter would accept
	// "alice" and hand back `/invite @alice `, so the first Enter would look
	// like a key that does nothing. The same name inside a sentence keeps Enter.
	const full = (text: string) => {
		const trigger = commandArgTrigger(text, text.length) ?? fail(`${text} raised no argument trigger`);
		const rows = completeCandidates(trigger, SOURCES);
		return rows[0] ?? fail(`${text} offered nothing`);
	};
	assertEquals(full("/invite @alice").keepsEnter, false, "a person written in full after a command");
	assertEquals(full("/invite @Alice").keepsEnter, false, "case does not make it half typed");
	assertEquals(full("/kick alice").keepsEnter, false, "a bare person written in full");
	assertEquals(full("/join lobby").keepsEnter, false, "a room written in full");
	assertEquals(full("/join #lobby").keepsEnter, false, "a hashed room written in full");
	assertEquals(full("/invite @ali").keepsEnter, true, "a person still being written");
	assertEquals(full("/join lo").keepsEnter, true, "a room still being written");
	const mention = completeCandidates(triggerAt("hello @alice", 12)!, SOURCES)[0];
	assertEquals(mention?.keepsEnter, true, "a mention inside a sentence");
});

Deno.test("in an agent's session a slash that opens the line lists the agent's commands, and the room's stay away", () => {
	const agent = listedCommands([
		{ name: "review", description: "Review the changes" },
		{ name: "plan", description: "Plan the work", hint: "what to plan" },
	]);
	const rows = (draft: string) =>
		composerCandidates(triggerAt(draft, draft.length), null, null, draft, new Set(), "ada", new Map(), [], agent);
	assertEquals(rows("/").map((row) => row.label), ["/plan", "/review"]);
	assertEquals(rows("/rev").map((row) => [row.insert, row.hint, row.keepsEnter]), [
		["/review ", "Review the changes", true],
	]);
	assertEquals(rows("/review")[0]?.keepsEnter, false, "written in full, Enter sends it");
	assertEquals(rows("/plan")[0]?.keepsEnter, true, "one that takes text leaves the reader at it");
	assertEquals(rows("/hel"), [], "a room command is not the agent's");
	assertEquals(rows("see /rev"), [], "an agent reads a command only where its line opens");
	const own = completeCandidates({ kind: "command", start: 0, query: "hel" }, SOURCES);
	assert(own.some((row) => row.label === "/help"), "the conversation's own field keeps the room's");
	const offered = completeCandidates({ kind: "command", start: 0, query: "hel" }, {
		...SOURCES,
		agentCommands: agent,
	});
	assertEquals(offered, [], "and the session's lists only the agent's");
});
