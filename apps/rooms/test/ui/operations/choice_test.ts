// The rows an operator sees and can tick.

import { assertEquals, assertNotEquals } from "@std/assert";
import type { OperatorRoomKind } from "../../../lib/operator/rows.ts";
import { OPERATOR_REFERENCE_KINDS } from "../../../lib/generated/application_data.ts";
import { filterTerms } from "../../../lib/operator/vocabulary.ts";
import type { RoomsOperatorState, StewardshipView } from "../../../web/ui/state/operations/capabilities.ts";
import { askedNothing, offKey } from "../../../web/ui/controls/list_filter.ts";
import {
	CHOICE_CATEGORIES,
	type ChoiceCategory,
	filterAnswers,
	filterBy,
	LIST_QUESTIONS,
	listRow,
	listRows,
	onlyReferenceKind,
} from "../../../web/ui/operations/operator_choice.ts";
import { fakeHandle } from "../../support/attached_link.ts";

const room = (name: string, more: Partial<StewardshipView>): StewardshipView => ({
	name,
	label: "",
	visibility: "listed",
	version: "1",
	stewardLink: null,
	managerLink: null,
	bridged: false,
	members: 0,
	expiresAt: null,
	...more,
});

Deno.test("a tick never passes to a replacement room or link, and an empty room is asked for as one", () => {
	const first = room("garden", {});
	const replacement = { ...first, version: "2" };
	const before = listRow("stewardships", first);
	const joined = listRow("stewardships", { ...first, members: 1 });
	assertEquals(before.key, joined.key);
	assertEquals(before.args, ["garden", "1", "empty"]);
	assertEquals(joined.args, ["garden", "1"]);
	assertNotEquals(before.key, listRow("stewardships", replacement).key);
	assertNotEquals(listRow("links", first).key, listRow("links", replacement).key);
});

Deno.test("a bridge's own room takes no tick", () => {
	const state = fakeHandle<RoomsOperatorState>({ stewardships: [room("lobby", {}), room("irc", { bridged: true })] });
	assertEquals(listRows(state, "stewardships").map(({ fixed }) => fixed ?? false), [false, true]);
});

Deno.test("the answers of one list are asked for beside what narrows the others", () => {
	const off = { ...askedNothing, off: new Set([offKey("kind", "listed"), offKey("members", "occupied")]) };
	const filter = filterBy("stewardships", "references:-membership stewardships:-empty", off);
	assertEquals(filter, "references:-membership stewardships:-listed stewardships:-occupied");
	assertEquals(filterAnswers("stewardships", filter), off);
	assertEquals(filterAnswers("rooms", filter), askedNothing);
	assertEquals(filterBy("stewardships", filter, askedNothing), "references:-membership");
});

Deno.test("pressing a kind of reference leaves out every other kind", () => {
	const filter = filterBy("references", "rooms:-irc", onlyReferenceKind("signaling"));
	assertEquals(filterTerms(filter, "rooms"), ["-irc"]);
	const left = filterTerms(filter, "references");
	assertEquals(OPERATOR_REFERENCE_KINDS.filter((kind) => !left.includes(`-${kind}`)), ["signaling"]);
});

Deno.test("a room another directory runs is not said to be empty", () => {
	const live = (id: string, kind: OperatorRoomKind) => ({
		id,
		kind,
		name: id,
		origin: "",
		proof: "local" as const,
		retainedCapabilities: 1,
		members: [],
		membersMore: false,
	});
	const state = fakeHandle<RoomsOperatorState>({
		rooms: [live("quiet", "local"), live("theirs", "peered"), live("coming", "pending-peered")],
	});
	assertEquals(listRows(state, "rooms").map(({ args }) => args), [["quiet", "empty"], ["theirs"], ["coming"]]);
});

Deno.test("the reader's own connection and name take no tick, and a name is told by its session too", () => {
	const named = (bo: string) => [
		{ nick: "ada", sessionId: "1", you: true },
		{ nick: "bo", sessionId: bo, you: false },
	];
	const state = fakeHandle<RoomsOperatorState>({
		registrations: named("2"),
		sessions: [{ id: "1", transport: "ws", nick: "ada", you: true }, {
			id: "2",
			transport: "ws",
			nick: "bo",
			you: false,
		}],
	});
	const open = (category: ChoiceCategory, held = state) => listRows(held, category).filter(({ fixed }) => !fixed);
	const [bo] = open("registrations");
	assertEquals(open("registrations").map(({ args }) => args), [["bo", "2"]]);
	assertEquals(open("sessions").map(({ args }) => args), [["2"]]);
	// The name taken by another session is another row, so a tick does not follow it.
	const [taken] = open("registrations", { ...state, registrations: named("3") });
	assertEquals(taken?.args, ["bo", "3"]);
	assertNotEquals(taken?.key, bo?.key);
});

Deno.test("no two questions of one list share an answer", () => {
	for (const category of CHOICE_CATEGORIES) {
		const values = (LIST_QUESTIONS[category] ?? []).flatMap(({ choices }) => choices.map(({ value }) => value));
		assertEquals(new Set(values).size, values.length, category);
	}
});
