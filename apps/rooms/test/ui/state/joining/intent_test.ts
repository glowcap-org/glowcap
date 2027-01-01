// What the reader meant, and what the join card shows because of it.
//
// The whole model is a precedence over evidence, so this drives the order
// itself rather than any one screen: which tier wins, what an act naming an
// empty value beats, and when the reader's own typing stops applying. Each of
// these was a way the card got an answer wrong before there was a model to get
// it right, and the first of them is the one anybody could see: following a
// link to a room in this page's directory put up a gate offering to join it
// somewhere else, because the address field still held the last address that
// had been typed and nothing in the link contradicted it.
//
// Validated by breaking what it covers, since a suite that has only ever run
// green has shown nothing. Weighing what this browser remembers above what the
// act said, the original defect, exactly, fails five of these. Letting an
// override outlive the act it was made under fails the sixth. What is not
// covered here is which act each surface files, because that is a question
// about the surfaces: `routes_test.ts` drives it through a real page.
//
// Run: `deno test --allow-read apps/rooms/test/ui/state/joining/intent_test.ts`.

/// <reference lib="dom" />

import { assert, assertEquals } from "../../../support/assert.ts";
import type { RoomConv } from "../../../../web/ui/state/chat/conversation.ts";

const { initializeApplication } = await import("../../../support/application.ts");
await initializeApplication();
const intent = await import("../../../../web/ui/state/joining/intent.ts");
const joining = await import("../../../../web/ui/state/joining/joining.ts");
const { policyForRoomPreset } = await import("../../../../web/ui/state/rooms/room_policy.ts");
const joinNick = await import("../../../../web/ui/state/joining/join_nick.ts");
// Asserted against the catalog rather than against a string spelled here: what
// these prove is which lead the card reaches for, and a needle copied out of
// the copy turns every wording change into a red test that has caught nothing.
const text = await import("../../../../lib/text/join.ts");
const { dirId } = await import("../../../../web/ui/rust/directory_id.ts");
const { directoryId } = await import("../../../../web/ui/rust/application.ts");
const { implied, named, settle } = intent;

const HOME = dirId("ocapn://home.iroh");
const AWAY = "ocapn://elsewhere.iroh";
const HOME_CONTEXT = joining.directoryDestinationContext({ id: HOME, address: HOME }, null, () => null);
const NOTHING: import("../../../../web/ui/state/joining/intent.ts").Remembered = { room: "", address: "", nick: "" };

/** The card, answered. `edits` defaults to the act's own, which is the state
 * every act starts in. */
function card(
	act: Omit<import("../../../../web/ui/state/joining/intent.ts").Act, "seq"> & { seq?: number },
	memory: Partial<import("../../../../web/ui/state/joining/intent.ts").Remembered> = {},
	edits: Partial<import("../../../../web/ui/state/joining/intent.ts").Edits> = {},
) {
	const seq = act.seq ?? 1;
	return joining.joinAnswers(
		{ ...act, seq },
		{ seq, ...edits },
		{ ...NOTHING, ...memory },
		HOME_CONTEXT,
	);
}

Deno.test("evidence is weighed in one order, strongest first", () => {
	assert(settle("typed", named("link"), "last", "").from === "edited", "typing lost to the link that asked");
	assert(settle(undefined, named("link"), "last", "").from === "named", "a named value lost to a habit");
	assert(settle(undefined, implied("here"), "last", "").from === "implied", "an implied value lost to a habit");
	assert(settle(undefined, undefined, "last", "").from === "recent", "what was used last was not offered");
	assert(settle(undefined, undefined, undefined, "fallback").from === "default", "nothing fell back to nothing");
	assert(settle(undefined, undefined, undefined, "fallback").value === "fallback", "the fallback was not the value");
});

Deno.test("an act naming an empty value still outranks what was used last", () => {
	// The one that mattered. An act that says "here" says it by naming the
	// empty field, and an empty field carrying an answer has to beat a
	// remembered address, or every link to a room on this page offers to join
	// it on the last directory anybody visited.
	const answers = card({ source: "link", room: named("arrivals"), address: implied("") }, { address: AWAY });
	assert(answers.address.value === "", "a link to a room here offered another directory");
	assert(answers.address.from === "implied", "the link's own directory was not the reason for the field");
	assert(answers.room.value === "arrivals", "the link did not name its room");
});

Deno.test("a link that gates a room here reads as this directory, however it says so", () => {
	// The route hands over the directory's dialable address rather than the
	// empty field, because it is naming a place rather than describing a form.
	// Reading every tier through "this page's own directory is the empty field"
	// is what makes the two the same answer.
	const byAddress = card({ source: "link", room: named("arrivals"), address: implied(HOME as string) }, {
		address: AWAY,
	});
	assert(byAddress.address.value === "", "the page's own address was offered as a foreign directory");
	assert(byAddress.address.from === "implied", "naming home by address lost the link's own evidence");
});

Deno.test("a link that names a directory is answered there, whatever was used last", () => {
	const answers = card({ source: "link", room: named("arrivals"), address: named(AWAY) }, {
		address: "ocapn://third.iroh",
	});
	assert(answers.address.value === AWAY, "the link's directory lost to a remembered one");
	assert(answers.address.from === "named", "a directory the link named did not read as named");
});

Deno.test("a remembered address that reaches home another way reads as home", () => {
	const address = `ocapn://${"ab".repeat(32)}.iroh`;
	const remembered = `${address}?direct-addresses=127.0.0.1:1`;
	const home = directoryId(address);
	assert(home != null, "the sample address names no directory");
	const answers = joining.joinAnswers(
		{ source: "restore", seq: 1 },
		{ seq: 1 },
		{ ...NOTHING, address: remembered },
		joining.directoryDestinationContext({ id: home, address }, null, () => null),
	);
	assert(answers.address.value === "", "the card offered home back as another directory");
});

Deno.test("typing the home directory's address keeps it explicit", () => {
	const answers = card({ source: "press", address: implied("") }, {}, { address: HOME });
	assert(answers.address.from === "edited", "the typed address lost to the implied directory");
	assert(answers.address.value === HOME, "the card erased the reader's explicit route to the home directory");
});

Deno.test("effective nicknames are offers, not prefilled exact intent", () => {
	// A link names a room and says nothing about who the reader will be. The
	// last successful nickname is an outcome, not a new answer: the connected
	// directory may offer it as a placeholder, while the value remains empty.
	const answers = card({ source: "link", room: named("arrivals"), address: implied("") }, {
		nick: "alice",
		room: "lobby",
	});
	assert(answers.nick.value === "", "a successful nickname outcome returned as exact intent");
	assert(answers.nick.from === "default", "an empty nickname field claimed the outcome was its answer");
	assert(answers.room.value === "arrivals", "the link's room lost to a remembered one");
});

Deno.test("the application's own defaults are not offered back as choices", () => {
	// Nobody who let the card default to `general` chose `general`, so it is
	// not held against them next time; the field stands blank and the
	// placeholder says what pressing Join would do.
	const answers = card({ source: "restore" }, { room: "general", nick: "guest" });
	assert(answers.room.value === "" && answers.room.from === "default", "a default room came back as a preference");
	assert(answers.nick.value === "" && answers.nick.from === "default", "a default name came back as a preference");
	assert(intent.keepable(" alice ", "guest") === " alice ", "a remembered name was silently trimmed");
});

Deno.test("paired room fields follow the draft destination across multiple directories", () => {
	const away = dirId(AWAY);
	const directory = (id: typeof HOME, name: string) =>
		({
			id,
			liveRooms: new Map([[name, { name }]]),
		}) as unknown as import("../../../../web/ui/state/rooms/directory.ts").DirView;
	const dirs = new Map([[HOME, directory(HOME, "deadnet/#nowhere")], [away, directory(away, "elsewhere")]]);
	const resolve = (address: string) => address === AWAY ? away : null;
	assert(
		joining.joinRoomOffers("", "deadnet", dirs, HOME_CONTEXT, resolve)[0] === "deadnet/#nowhere",
		"the linked rail offered the previous foreign directory instead of the empty address's destination",
	);
	assert(
		joining.joinRoomOffers(AWAY, "", dirs, HOME_CONTEXT, resolve)[0] === "elsewhere",
		"the explicit foreign destination retained home offers",
	);
	assert(
		joining.joinRoomOffers("ocapn://unknown.iroh", "", dirs, HOME_CONTEXT, resolve).length === 0,
		"an unknown explicit destination claimed home offers",
	);
	const attached = joining.directoryDestinationContext(null, AWAY, resolve);
	assert(
		joining.joinRoomOffers("", "", dirs, attached, resolve)[0] === "elsewhere",
		"an attached workspace ignored its default directory",
	);
});

Deno.test("a name choice is replaced only by a name the directory does not know its reader by", () => {
	const directory = (nick: string, requestedNick: string) =>
		({
			nick,
			requestedNick,
			requestedAllocation: "automatic",
		}) as import("../../../../web/ui/state/rooms/directory.ts").DirView;
	const held = { kind: "automatic", base: "ada" } as const;
	const exact = (name: string) => ({ kind: "exact", name }) as const;
	const none = { kind: "none" } as const;
	const granted = directory("ada-2", "ada");
	assertEquals(joinNick.nicknameChoice(granted, none), held, "watching changed the name");
	assertEquals(joinNick.nicknameChoice(granted, exact("ada-2")), held, "the granted name registered again");
	assertEquals(joinNick.nicknameChoice(granted, exact("ada")), exact("ada"), "a typed name was swapped for another");
	assertEquals(
		joinNick.nicknameChoice(directory("", "ada"), exact("ada")),
		held,
		"a pending name was asked for twice",
	);
	assertEquals(joinNick.nicknameChoice(undefined, none), exact(""), "a new directory was given a name");
	for (const [dir, name] of [[granted, "ada-2"], [directory("", "ada"), "ada"], [directory("", ""), ""]] as const) {
		assertEquals(joinNick.heldName(dir), name);
	}
});

Deno.test("room nickname availability uses only live registration or exact roster evidence", () => {
	const room = {
		type: "room",
		key: "home/general",
		id: "general",
		dir: HOME,
		membership: { state: "joined" },
		held: false,
	} as import("../../../../web/ui/state/chat/conversation.ts").RoomConv;
	const conversations = new Map([[room.key, room]]);
	const standing: import("../../../../lib/room/presence.ts").RoomMemberState = { online: true, away: "" };
	const members = new Map([[
		room.key,
		new Map([
			["home-name", standing],
			["Alice", standing],
			["alice-2", standing],
		]),
	]]);
	const target = { directory: HOME, link: null, room: "GENERAL" };
	assert(
		joinNick.joinNickAvailability("alice", target, { granted: "home-name" }, null, conversations, members).kind ===
			"taken",
		"a folded roster collision was not known to be taken",
	);
	const taken = joinNick.joinNickAvailability(
		"Alice",
		target,
		{ granted: "home-name" },
		null,
		conversations,
		members,
	);
	assert(
		taken.kind === "taken" && taken.source === "room" && taken.suggestion === "Alice-3",
		"the room collision did not skip an occupied suffix",
	);
	assert(
		joinNick.joinNickAvailability("home-name", target, { granted: "home-name" }, null, conversations, members)
			.kind ===
			"available",
		"the reader's own granted room seat was called a collision",
	);
	assert(
		joinNick.joinNickAvailability("new-name", target, { granted: "home-name" }, null, conversations, members)
			.kind ===
			"available",
		"an absent name in a received roster was not known to be available",
	);
	assert(
		joinNick.joinNickAvailability(
			"alice",
			{ ...target, room: "elsewhere" },
			{ granted: "home-name" },
			null,
			conversations,
			members,
		)
			.kind === "unknown",
		"one room's roster claimed knowledge about another room",
	);
	assert(
		joinNick.joinNickAvailability(
			"alice",
			{ ...target, link: "ocapn://room.example/s/general" },
			{ granted: "home-name" },
			null,
			conversations,
			members,
		)
			.kind === "unknown",
		"a pasted link was matched to a room by its name",
	);
	assert(
		joinNick.joinNickAvailability("alice", target, { granted: "home-name" }, null, conversations, new Map())
			.kind === "unknown",
		"a missing roster was mistaken for an empty authoritative one",
	);
	const directoryTaken = joinNick.joinNickAvailability(
		"alice",
		{ ...target, room: "a room this tab has never joined" },
		{ granted: "home-name" },
		["Alice", "alice-2"],
		new Map(),
		new Map(),
	);
	assert(
		directoryTaken.kind === "taken" && directoryTaken.source === "directory" &&
			directoryTaken.suggestion === "alice-3",
		"a live directory registration did not reserve its name or skip its occupied suffix",
	);
	assert(
		joinNick.joinNickAvailability(
			"alice",
			{ ...target, room: "a room this tab has never joined" },
			{ requested: "Alice" },
			["Alice", "alice-2"],
			new Map(),
			new Map(),
		).kind === "unknown",
		"this tab's own pending registration, listed before its grant, was called a collision",
	);
});

Deno.test("a lock is never offered from a past visit", () => {
	// A private room is minted for good on submit, so a lock remembered from
	// last week would mint one nobody asked for.
	const answers = card({ source: "restore" }, { room: "lobby" });
	assert(answers.roomPreset.value === "open", "the card opened restricted with nobody having pressed it");
	assert(answers.roomPreset.from === "default", "room access claimed evidence behind it");
});

Deno.test("what the reader typed applies to the act they typed it under, and no other", () => {
	const gate = { source: "link" as const, room: named("arrivals"), address: implied(""), seq: 4 };
	const mine = card(gate, {}, { seq: 4, room: "somewhere-else" });
	assert(mine.room.value === "somewhere-else", "an override of the link's room did not take");
	assert(mine.room.from === "edited", "typing did not read as the reader's own");
	// The reader goes somewhere else, which asks a different question. Nothing
	// clears the override. It stops being an answer to what is being asked.
	const later = card({ ...gate, room: named("departures"), seq: 5 }, {}, { seq: 4, room: "somewhere-else" });
	assert(later.room.value === "departures", "an answer to an earlier question followed the reader");
	assert(later.room.from === "named", "the new link's room did not read as named");
});

Deno.test("an override made under an older act does not ride back in on a new edit", () => {
	// Filing an act does not clear what the reader typed under the last one;
	// the act it belongs to is what makes it apply. So anything that *writes*
	// an override has to build on the ones that still apply rather than on
	// whatever is stored, or an address typed two rooms ago comes back the
	// moment the reader touches any other field.
	const stale = { seq: 4, address: "ocapn://somewhere-old.iroh" };
	const now = { source: "link" as const, room: named("arrivals"), address: implied(""), seq: 7 };
	const kept = intent.current(stale, now);
	assert(kept.address === undefined, "an override from an earlier act was carried into this one");
	assert(kept.seq === 7, "the surviving overrides were not filed against the act on the table");
	// And the ones made under this act do survive, which is the half that makes
	// the guard a rule rather than a reset.
	const mine = { seq: 7, address: "ocapn://chosen.iroh" };
	assert(intent.current(mine, now).address === "ocapn://chosen.iroh", "the reader's own answer was dropped");
});

Deno.test("a room link pasted into the join card is a link, not a directory", () => {
	const link = "ocapn://peer.tcp/s/swissnum";
	assert(joining.looksLikeRoomLink(link), "a sturdyref was not read as a room link");
	assert(!joining.looksLikeRoomLink("ocapn://peer.tcp"), "a directory address was read as a room link");
	assert(!joining.looksLikeRoomLink("lobby"), "a room name was read as a room link");

	const fromLocator = joining.typedRoomLink(link, "plans");
	assert(
		fromLocator !== null && fromLocator.link === link && fromLocator.label === "plans",
		"a link in the address field was not taken as one",
	);
	const exactLabel = joining.typedRoomLink(link, " plans ");
	assert(exactLabel?.label === " plans ", "a room-link label was silently trimmed");
	const unlabeled = joining.typedRoomLink(link, "");
	assert(unlabeled !== null && unlabeled.label === "", "a link with no name invented a label");
	const fromRoom = joining.typedRoomLink("", link);
	assert(
		fromRoom !== null && fromRoom.link === link && fromRoom.label === "",
		"a link in the room field was not taken as one",
	);
	assert(
		joining.typedRoomLink("ocapn://peer.tcp", "lobby") === null,
		"a directory join was classified as a room link",
	);

	const byName = joining.parseRoomJoin("lobby");
	assert(byName !== null && byName.kind === "name" && byName.name === "lobby", "/join a name was not a name");
	const hashed = joining.parseRoomJoin("#lobby");
	assert(hashed !== null && hashed.kind === "name" && hashed.name === "lobby", "/join #lobby kept the hash");
	const byLink = joining.parseRoomJoin(link);
	assert(byLink !== null && byLink.kind === "link" && byLink.link === link, "/join a sturdyref was not a link");
	assert(joining.parseRoomJoin("") === null, "an empty /join was treated as a destination");

	const answers = card({ source: "press" }, {}, { seq: 1, address: link, room: "plans" });
	const lead = joining.joinLead(answers, "this page's directory");
	assert(
		lead.includes(text.joinLeadLink),
		"pasting a room entry link did not change what the card said it was for",
	);
	assert(!lead.includes(text.joinLeadPlain), "a room link was offered the lead for a room the reader might create");
});

Deno.test("a live room keeps its own access, whatever its case and whichever access was chosen", () => {
	const lists = (room: string, offers: "participant" | "observer" | null) =>
		new Map([[HOME, {
			id: HOME,
			session: "connected",
			liveRooms: new Map([[room, { name: room, offers }]]),
		}]]) as unknown as Dirs;
	const resolved = (name: string, roomPreset: "open" | "moderated" | "private", dirs: Dirs) => {
		const { standing, fixed, act, watches } = joining.resolveJoin(
			card({ source: "press" }, {}, { room: name, roomPreset }),
			{ convs: new Map(), dirs },
			HOME_CONTEXT,
			at,
		);
		return { standing, fixed, act, watches };
	};
	for (const roomPreset of ["open", "moderated", "private"] as const) {
		// An empty field names the default room, which fixes its access as a typed name does.
		assertEquals(resolved("", roomPreset, lists("general", "participant")), {
			standing: "open",
			fixed: true,
			act: "join",
			watches: true,
		});
		assertEquals(resolved("Plans", roomPreset, lists("plans", "observer")), {
			standing: "moderated",
			fixed: true,
			act: "join",
			watches: true,
		});
		assertEquals(resolved("quiet", roomPreset, lists("plans", "observer")), {
			standing: roomPreset,
			fixed: false,
			act: "create",
			watches: false,
		});
	}
});

Deno.test("a room this tab already has opens from the card, and only a watched one still offers to join", () => {
	const holding = (seat: { watching: boolean } | null, room: Record<string, unknown> = {}) => {
		const conv = {
			type: "room",
			key: "held",
			id: "plans",
			dir: HOME,
			held: false,
			publicationId: "plans-id",
			policy: policyForRoomPreset("moderated"),
			membership: seat == null ? { state: "unavailable", issue: "" } : { state: "joined", seat },
			...room,
		} as unknown as RoomConv;
		return { convs: new Map([[conv.key, conv]]), dirs: new Map() as Dirs };
	};
	const resolved = (name: string, state: ReturnType<typeof holding>, address = "") => {
		const { standing, fixed, act, watches, held } = joining.resolveJoin(
			card({ source: "press" }, {}, { room: name, roomPreset: "private", address }),
			state,
			HOME_CONTEXT,
			(typed) => typed === OTHER_DOOR ? HOME : at(typed),
		);
		return { standing, fixed, act, watches, held: held?.key };
	};
	const OTHER_DOOR = `${HOME}?by=relay`;
	const open = { standing: "moderated", fixed: true, act: "open", watches: false, held: "held" };
	assertEquals(resolved("PLANS", holding({ watching: false })), open);
	assertEquals(resolved("plans", holding(null)), open);
	assertEquals(resolved("plans", holding({ watching: true })), { ...open, act: "join", watches: true });
	assertEquals(resolved("other", holding({ watching: false })).held, undefined);
	// The live list gives a room another id than the one it was looked up by.
	const relisted = {
		...holding({ watching: false }, { publicationId: "looked-up" }),
		dirs: new Map([[dirId(HOME), {
			session: "connected",
			liveRooms: new Map([["plans", { id: "listed", name: "plans", offers: "observer" }]]),
		}]]) as unknown as Dirs,
	};
	assertEquals(resolved("plans", relisted), open);
	// Opening it needs no connection to its directory.
	const lost = {
		...holding({ watching: true }),
		dirs: new Map([[dirId(HOME), { session: "disconnected" }]]) as unknown as Dirs,
	};
	assertEquals(resolved("plans", lost), open);
	// Another address for its directory asks to reach it that way instead.
	const reached = {
		...holding({ watching: false }),
		dirs: new Map([[dirId(HOME), {
			session: "connected",
			address: HOME,
			liveRooms: new Map(),
		}]]) as unknown as Dirs,
	};
	assertEquals(resolved("plans", reached, HOME), open);
	assertEquals(resolved("plans", reached, OTHER_DOOR).act, "create");
	// A private room goes by its exact label.
	const secret = holding({ watching: false }, { held: true, policy: policyForRoomPreset("private") });
	assertEquals(resolved("plans", secret), { ...open, standing: "private" });
	assertEquals(resolved("Plans", secret).held, undefined);
});

Deno.test("the card says what it is for once, and only an address gets to say it", () => {
	const gate = card({ source: "link", room: named("arrivals"), address: implied("") });
	assert(
		joining.joinLead(gate, "this page's directory").includes(
			text.joinLeadNamedRoom("arrivals", "this page's directory"),
		),
		"a link's gate did not say what it was gating",
	);
	// A directory named with no room is still an address worth stating, and it
	// asks for the one thing it is missing.
	const toADirectory = card({ source: "link", address: named(AWAY) });
	assert(
		joining.joinLead(toADirectory, "elsewhere").includes(text.joinLeadNamedDirectory("elsewhere")),
		"a link naming only a directory did not ask for a room",
	);
	// A press that already named the room is a gate on that room: say so, and
	// ask for the name, without talking like an address they followed.
	const pressed = card({ source: "press", room: named("arrivals"), address: implied("") });
	assert(
		!joining.joinLead(pressed, "this page's directory").includes(
			text.joinLeadNamedRoom("arrivals", "this page's directory"),
		),
		"a room the reader just typed was described as an address they followed",
	);
	assert(
		joining.joinLead(pressed, "this page's directory").includes(
			text.joinLeadPressedRoom("arrivals", "this page's directory"),
		),
		"a pressed room gate did not ask for a name",
	);
	// And what this browser merely remembers is an offer, never a destination.
	const cold = card({ source: "restore" }, { room: "lobby", address: AWAY });
	assert(
		!joining.joinLead(cold, "elsewhere").includes(text.joinLeadNamedDirectory("elsewhere")),
		"what was used last was described as somewhere the reader was going",
	);
});

type Dirs = ReadonlyMap<
	import("../../../../web/ui/rust/directory_id.ts").DirId,
	import("../../../../web/ui/state/rooms/directory.ts").DirView
>;
type Phase = import("../../../../web/ui/state/rooms/directory.ts").SessionPhase;
const SERVED = dirId("ocapn://served.iroh");
const at = (address: string) => address.startsWith("ocapn://") ? dirId(address) : null;

/** The act and the color the card shows for `address`, with `held` directories
 * at these phases and their colors in order. */
function drawn(
	address: string,
	held: readonly (readonly [string, Phase])[],
	{ home = HOME as string | null, served = SERVED as string | null, away = false } = {},
) {
	const context = joining.directoryDestinationContext(
		home === null ? null : { id: dirId(home), address: home },
		served,
		at,
		away,
	);
	const dirs = new Map(
		held.map(([id, session], slot) => [id, { id, session, slot, liveRooms: new Map() }]),
	) as unknown as Dirs;
	const { act } = joining.resolveJoin(
		card({ source: "press" }, {}, { address }),
		{ convs: new Map(), dirs },
		context,
		at,
	);
	const aimed = joining.joinNickTarget(address, "", context, at)?.directory ?? null;
	return { act, mark: joining.joinMark(act, aimed, dirs, context) };
}

Deno.test("where an address field is aimed has one name, whoever is saying it", () => {
	const aimed = (address: string) => joining.destinationName(address, at(address), HOME_CONTEXT, "this directory");
	assertEquals(aimed(""), "this directory");
	assertEquals(aimed(HOME), "this directory");
	assertEquals(aimed(AWAY), "elsewhere");
	assertEquals(aimed("not an address"), "that directory");
});

// The card's half of `test/rooms/join_card_laws`: every phase of every directory
// a card can be aimed at.
Deno.test("a card connects first, in orange, unless its directory is connected or opens on the way", () => {
	const phases = [null, "connecting", "connected", "reconnecting", "disconnected"] as const;
	const only = ["connected"];
	const cases = [
		{ why: "this server's own", address: SERVED, joins: phases },
		{ why: "home here", address: "", home: SERVED, joins: phases },
		{ why: "this server's own, away", address: SERVED, away: true, joins: only },
		{ why: "home here, away", address: "", home: SERVED, away: true, joins: only },
		{ why: "home elsewhere", address: "", joins: phases.slice(0, 4) },
		{ why: "home elsewhere, typed", address: HOME, away: true, joins: phases.slice(0, 4) },
		{ why: "another", address: AWAY, joins: only },
		{ why: "no directory", address: "not an address", joins: [] },
	];
	for (const { why, address, joins, home = HOME, away } of cases) {
		const aimed = at(address === "" ? home : address);
		for (const phase of phases) {
			const { act, mark } = drawn(address, aimed == null || phase == null ? [] : [[aimed, phase]], {
				home,
				away,
			});
			const joined = (joins as readonly unknown[]).includes(phase);
			assertEquals(act, joined ? "join" : "connect", `${why}, ${phase}`);
			assertEquals(mark === "unknown", !joined, `${why}, ${phase}`);
		}
	}
	// A blank address that means nothing has no color.
	assertEquals(drawn("", [], { home: null, served: null }), { act: "join", mark: undefined });
});

Deno.test("a failure to connect goes once the card has nothing left to connect", async () => {
	const { stillAsked } = await import("../../../../web/ui/cards/join_card_error.ts");
	const asked = { address: "", room: "", nick: "ada" };
	const failed = { field: "address", text: "The server did not answer.", connecting: true, asked } as const;
	assert(stillAsked(failed, asked, true), "it stands while the card still asks to connect");
	assert(!stillAsked(failed, asked, false), "it outlived the connection it said was missing");
	assert(stillAsked({ ...failed, connecting: undefined }, asked, false), "another address refusal went with it");
});

Deno.test("a connected directory with no color of its own wears home's", () => {
	const held = [1, 2, 3, 4, 5, 6].map((n) => [dirId(`ocapn://dir-${n}.iroh`), "connected"] as const);
	assertEquals(drawn("ocapn://dir-3.iroh", held), { act: "join", mark: "home" });
	assertEquals(drawn("ocapn://dir-3.iroh", held.slice(0, 3)), { act: "join", mark: "2" });
	assertEquals(drawn(AWAY, [[AWAY, "connected"]], { home: null }), { act: "join", mark: "home" });
});
