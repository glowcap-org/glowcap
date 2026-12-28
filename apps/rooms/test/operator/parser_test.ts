// Operator tuple adapters enforce bounded schemas and preserve complete pages through their wire round trip.
import { parseDiagnosticRows } from "../../lib/diagnostics.ts";
import { parseListenerRows } from "../../lib/listeners.ts";
import {
	type OperatorPage,
	operatorPageAnswer,
	parseChangedSinceAnswer,
	parseOperatorPageAnswer,
} from "../../lib/operator.ts";
import { MAX_OPERATOR_CURSOR } from "../../lib/limits.ts";
import { parseOperatorSnapshotJson } from "../../lib/operator_snapshot.ts";
import { OPERATOR_CATEGORIES } from "../../lib/operator_vocabulary.ts";
import { assert, assertEquals } from "../assert.ts";

function refusal(work: () => unknown): string {
	try {
		work();
		return "";
	} catch (error) {
		return error instanceof Error ? error.message : String(error);
	}
}

function refused(work: () => unknown): boolean {
	try {
		work();
		return false;
	} catch {
		return true;
	}
}

Deno.test("operator and diagnostic tuple adapters enforce their bounded row schemas", () => {
	const oversized = "x".repeat(64 * 1024 + 1);
	assertEquals(
		refusal(() => parseOperatorPageAnswer("registrations", [1n, null, [[oversized, "session", false]], 1n])),
		"the Rooms operator answered an out-of-bounds inventory row",
	);
	assertEquals(
		refusal(() =>
			parseOperatorPageAnswer("rooms", [
				1n,
				null,
				[["room-id", "local", "general", "", "local", 0n, [[oversized, "session", ""]], false]],
				1n,
			])
		),
		"the Rooms operator answered an invalid room page",
	);
	assertEquals(refused(() => parseDiagnosticRows([["room", oversized, "live"]])), true);
	assertEquals(refused(() => parseDiagnosticRows([["room", "general", "live", "surplus"]])), true);
});

Deno.test("lists that stood answer nothing, and only a revision answers that they moved", () => {
	assertEquals(parseChangedSinceAnswer(null), null);
	assert(parseChangedSinceAnswer(0n) === 0n, "the first revision was not answered");
	assert(parseChangedSinceAnswer(7n) === 7n, "a revision was not answered as sent");
	for (const raw of [-1n, 7, "7", undefined, [7n]]) {
		assertEquals(
			refusal(() => parseChangedSinceAnswer(raw)),
			"the Rooms operator answered an invalid revision",
		);
	}
});

Deno.test("a malformed operator page names the page it refuses", () => {
	const page = (category: Parameters<typeof parseOperatorPageAnswer>[0], rows: unknown) =>
		refusal(() => parseOperatorPageAnswer(category, [1n, null, rows, 1n]));
	assertEquals(
		page("references", [["id", "membership", "owner", "room", "member", 7, false]]),
		"the Rooms operator answered an invalid reference page",
	);
	assertEquals(page("trouble", [["source", "reason", 0n]]), "the Rooms operator answered an invalid trouble page");
	assertEquals(
		page("rooms", [["room-id", "local", "general", "", "local", null, [["nick", 1, "here"]], false]]),
		"the Rooms operator answered an invalid room page",
	);
	assertEquals(
		page("sessions", [["id", "tcp", "nick", "yes"]]),
		"the Rooms operator answered an invalid inventory row",
	);
	assertEquals(page("links", [["name", 3, "listed", "1"]]), "the Rooms operator answered an invalid inventory row");
	assertEquals(page("trouble", "rows"), "the Rooms operator answered an invalid category page");
	assertEquals(
		refusal(() => parseOperatorPageAnswer("links", [1n, null, []])),
		"the Rooms operator answered an invalid snapshot page",
	);
});

Deno.test("a cursor that is not text a directory writes is refused by every reader of one", () => {
	const each = <T>(value: T) => Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, value]));
	const snapshot = (next: unknown) =>
		JSON.stringify({ ...each([]), revision: "1", next: { ...each(null), links: next }, totals: each(0) });
	assertEquals(parseOperatorSnapshotJson(snapshot("4:nameid")).next.links, "4:nameid");
	assertEquals(parseOperatorPageAnswer("links", [1n, "4:nameid", [], 0n]).next, "4:nameid");
	for (const next of [3, "", "x".repeat(MAX_OPERATOR_CURSOR + 1)]) {
		assertEquals(
			refusal(() => parseOperatorPageAnswer("links", [1n, next, [], 0n])),
			"the Rooms operator answered an invalid snapshot page",
		);
		assert(refused(() => parseOperatorSnapshotJson(snapshot(next))), `a snapshot took ${String(next).slice(0, 8)}`);
	}
});

Deno.test("an operator page survives the answer-and-parse round trip", () => {
	// The encoder and the parser are the two directions of one wire form, and
	// a durable session facet re-encodes what it parsed, so a field one side
	// carries and the other drops breaks every attached view. The caller mark
	// is the field that once went missing on the answering side.
	const pages: OperatorPage[] = [
		{
			category: "registrations",
			revision: 7n,
			next: "2:20alice",
			total: 40,
			rows: [
				{ nick: "alice", sessionId: "one", you: false },
				{ nick: "jim", sessionId: "two", you: true },
			],
		},
		{
			category: "sessions",
			revision: 7n,
			next: null,
			total: 2,
			rows: [
				{ id: "one", transport: "iroh", nick: "alice", you: false },
				{ id: "two", transport: "iroh", nick: "jim", you: true },
			],
		},
		{
			category: "references",
			revision: 7n,
			next: null,
			total: 1,
			rows: [{
				id: "one",
				kind: "registration",
				owner: "jim",
				room: "",
				member: "",
				detail: "nickname registration",
				you: true,
			}],
		},
		{
			category: "links",
			revision: 7n,
			next: null,
			total: 1,
			rows: [{ name: "garden", label: "Garden", visibility: "private", version: "4" }],
		},
		{
			category: "stewardships",
			revision: 7n,
			next: null,
			total: 1,
			rows: [{
				name: "garden",
				label: "Garden",
				visibility: "private",
				version: "a.1.0.0.0",
				steward: null,
				manager: null,
				bridged: false,
				members: 2,
			}],
		},
	];
	for (const page of pages) {
		const back = parseOperatorPageAnswer(page.category, operatorPageAnswer(page));
		// Piecewise, because the shared assert stringifies and a revision is a
		// bigint JSON will not carry.
		assertEquals(back.revision === page.revision, true);
		assertEquals(back.next, page.next);
		assertEquals(back.total, page.total);
		assertEquals(back.rows, page.rows);
	}
});

Deno.test("listener tuple adapters enforce exact and consistent rows", () => {
	const row = ["tcp", "TCP", "", "", [], "", 0n, "", false];
	assertEquals(parseListenerRows([row])[0]?.id, null);
	assertEquals(refused(() => parseListenerRows([[...row, "surplus"]])), true);
	assertEquals(
		refused(() =>
			parseListenerRows([["tcp", "TCP", "", "", [["bind", "host", "hint", "surplus"]], "", 0n, "", false]])
		),
		true,
	);
	assertEquals(refused(() => parseListenerRows([["tcp", "TCP", "", "", [], "", 0n, "tcp://live", false]])), true);
});
