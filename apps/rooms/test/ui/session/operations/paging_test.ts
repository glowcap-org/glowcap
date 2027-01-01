// A reread of the operator inventory keeps the rows its reader loaded.
import { parseOperatorPage } from "../../../../lib/operator/snapshot.ts";
import { OPERATOR_CATEGORIES, type OperatorCategory } from "../../../../lib/operator/vocabulary.ts";
import { MAX_OPERATOR_CURSOR } from "../../../../lib/generated/application_data.ts";
import type {
	OperatorPage,
	OperatorReferenceRow,
	OperatorRoomRow,
	StewardshipRow,
} from "../../../../lib/operator/rows.ts";
import type { RoomsOperatorState } from "../../../../web/ui/state/operations/capabilities.ts";
import {
	appendOperatorPage,
	MAX_OPERATOR_ROWS,
	readToDepth,
} from "../../../../web/ui/state/operations/operator_facts.ts";
import { loadOperatorMore } from "../../../../web/ui/session/operations/operator_reader.ts";
import { operatorRoomWith } from "../../../../lib/text/operator.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

const each = <T>(value: T): Record<OperatorCategory, T> => ({
	stewardships: value,
	links: value,
	registrations: value,
	sessions: value,
	rooms: value,
	references: value,
	trouble: value,
});

/** An inventory whose trouble list has `held` rows, read `page` at a time. */
function inventory(read: number, held: number): RoomsOperatorState {
	return {
		selection: "s",
		revision: "1",
		stewardships: [],
		links: [],
		registrations: [],
		sessions: [],
		rooms: [],
		references: [],
		trouble: Array.from({ length: read }, (_, at) => ({ source: `row ${at}`, reason: "", count: 1 })),
		next: { ...each(null), trouble: read < held ? String(read) : null },
		totals: { ...each(0), trouble: held },
		search: "",
		filter: "",
	};
}

/** A directory holding `held` trouble rows at `revision`, answering `size`
 * rows a page after the row its cursor counts and counting its reads. */
function directory(held: number, size: number, revision = 1n) {
	const served = { reads: 0 };
	const nextPage = (state: RoomsOperatorState, category: OperatorCategory): Promise<OperatorPage> => {
		served.reads += 1;
		assertEquals(category, "trouble");
		const from = Number(state.next.trouble ?? held);
		const rows = inventory(Math.min(from + size, held), held).trouble.slice(from);
		return Promise.resolve({
			category: "trouble",
			revision,
			next: from + rows.length < held ? String(from + rows.length) : null,
			total: held,
			rows,
		});
	};
	return { served, nextPage };
}
const depth = (trouble: number) => () => ({ trouble });
/** What a page says beside its rows, where a test reads only the rows. */
const rest = { revision: 1n, next: null, total: 2 };
/** A read that kept its rows. */
async function whole(
	fresh: RoomsOperatorState,
	want: Parameters<typeof readToDepth>[1],
	nextPage: Parameters<typeof readToDepth>[2],
): Promise<RoomsOperatorState> {
	let kept: RoomsOperatorState | undefined;
	await readToDepth(fresh, want, nextPage, (lists) => kept = lists);
	if (kept === undefined) throw new Error("the read kept nothing, as if nobody waited for it");
	return kept;
}

Deno.test("a reread of the operator inventory reads on to the depth its reader loaded", async () => {
	assertEquals(OPERATOR_CATEGORIES.length, Object.keys(each(0)).length);
	// Nothing more was loaded, so nothing more is read.
	const none = directory(9, 2);
	assertEquals((await whole(inventory(2, 9), depth(2), none.nextPage)).trouble.length, 2);
	assertEquals(none.served.reads, 0);
	// Three pages were shown, so two more are read, each after the last.
	const three = directory(9, 2);
	const deep = await whole(inventory(2, 9), depth(6), three.nextPage);
	assertEquals(deep.trouble.map((row) => row.source), inventory(6, 9).trouble.map((row) => row.source));
	assertEquals([three.served.reads, deep.next.trouble], [2, "6"]);
	// The list got shorter under its reader. The read stops at its end.
	const shorter = await whole(inventory(2, 3), depth(6), directory(3, 2).nextPage);
	assertEquals([shorter.trouble.length, shorter.next.trouble], [3, null]);
});

Deno.test("a reader who loads more while the reread runs gets that page too", async () => {
	const { served, nextPage } = directory(9, 2);
	let want = 4;
	const deep = await whole(inventory(2, 9), () => ({ trouble: want }), (state, category) => {
		want = 6;
		return nextPage(state, category);
	});
	assertEquals([deep.trouble.length, served.reads], [6, 2]);
});

Deno.test("a reread nobody is waiting for stops reading", async () => {
	const { served, nextPage } = directory(9, 2);
	let live = true;
	let kept = false;
	await readToDepth(inventory(2, 9), () => live ? { trouble: 8 } : null, (state, category) => {
		live = false;
		return nextPage(state, category);
	}, () => kept = true);
	assertEquals([kept, served.reads], [false, 1]);
});

Deno.test("a page of a directory that changed since continues the rows before it", async () => {
	const { served, nextPage } = directory(9, 2, 2n);
	const deep = await whole(inventory(2, 9), depth(6), nextPage);
	assertEquals([deep.trouble.length, served.reads, deep.next.trouble], [6, 2, "6"]);
});

Deno.test("a row that moved down its list between two pages is shown once", async () => {
	const held: RoomsOperatorState = {
		...inventory(0, 0),
		links: [{ name: "a", label: "", visibility: "listed", version: "1" }, {
			name: "b",
			label: "",
			visibility: "listed",
			version: "1",
		}],
		next: { ...each(null), links: "b" },
	};
	const page: OperatorPage = {
		category: "links",
		revision: 2n,
		next: null,
		total: 3,
		rows: [{ name: "a", label: "", visibility: "listed", version: "1" }, {
			name: "c",
			label: "",
			visibility: "listed",
			version: "1",
		}],
	};
	const deep = await whole(held, () => ({ links: 4 }), () => Promise.resolve(page));
	assertEquals(deep.links.map((row) => row.name), ["a", "b", "c"]);
});

Deno.test("a refused page refuses the whole read", async () => {
	const { nextPage } = directory(9, 2);
	const refusal = new Error("refused");
	let met: unknown;
	await readToDepth(
		inventory(2, 9),
		depth(8),
		(state, category) => state.trouble.length < 4 ? nextPage(state, category) : Promise.reject(refusal),
		() => {
			throw new Error("a refused read kept its rows");
		},
	).catch((error) => met = error);
	assert(met === refusal, "the read did not carry the page's refusal");
});

Deno.test("a page that adds nothing ends the read of its list", async () => {
	let reads = 0;
	await readToDepth(inventory(2, 9), depth(6), () => {
		reads += 1;
		return Promise.resolve({ category: "trouble", revision: 1n, next: "2", total: 9, rows: [] });
	}, () => {});
	assertEquals(reads, 1);
	// A page of rows already held adds nothing either, whatever it says comes next.
	const link = { name: "a", label: "", visibility: "listed", version: "1" } as const;
	const held = { ...inventory(0, 0), links: [link], next: { ...each(null), links: "a" } };
	const kept = await whole(held, () => ({ links: 4 }), () => {
		reads += 1;
		return Promise.resolve({ category: "links", revision: 1n, next: "a", total: 9, rows: [link] });
	});
	assertEquals([reads, kept.links.length], [2, 1]);
});

Deno.test("every list tells a row it holds from a new one by what names the row", () => {
	const stewardship = (name: string, bridged: boolean): StewardshipRow => ({
		name,
		label: "",
		visibility: "listed",
		version: "1",
		steward: null,
		manager: null,
		bridged,
		members: 0,
		expiresIn: null,
	});
	const room = (id: string): OperatorRoomRow => ({
		id,
		kind: "local",
		name: "garden",
		origin: "",
		proof: "local",
		retainedCapabilities: 0,
		members: [],
		membersMore: false,
	});
	const reference = (id: string): OperatorReferenceRow => ({
		id,
		kind: "membership",
		owner: "",
		room: "garden",
		member: "amy",
		detail: "",
		you: false,
	});
	// Two rows of each list that differ only in what names them.
	const pages: OperatorPage[] = [
		{ category: "stewardships", rows: [stewardship("a", false), stewardship("a", true)], ...rest },
		{
			category: "links",
			rows: ["a", "b"].map((name) => ({ name, label: "", visibility: "listed", version: "1" })),
			...rest,
		},
		{ category: "registrations", rows: ["a", "b"].map((nick) => ({ nick, sessionId: "s", you: false })), ...rest },
		{
			category: "sessions",
			rows: ["a", "b"].map((id) => ({ id, transport: "t", nick: "n", you: false })),
			...rest,
		},
		{ category: "rooms", rows: [room("a"), room("b")], ...rest },
		{ category: "references", rows: [reference("a"), reference("b")], ...rest },
	];
	for (const page of pages) {
		const once = appendOperatorPage(inventory(0, 0), page);
		assertEquals(once[page.category].length, 2, `${page.category} took two rows for one`);
		assertEquals(appendOperatorPage(once, page)[page.category].length, 2, `${page.category} held a row twice`);
	}
});

Deno.test("a page as the session answers it names where the next one starts", () => {
	const page = parseOperatorPage("trouble", { revision: "7", next: "3:abcd", total: 0, rows: [] });
	assert(page.revision === 7n, "the revision is a number however many digits it has");
	assertEquals([page.category, page.next], ["trouble", "3:abcd"]);
	for (
		const wrong of [
			{ next: null, total: 0, rows: [] },
			{ revision: 7, next: null, total: 0, rows: [] },
			{ revision: "7", next: 2, total: 0, rows: [] },
			{ revision: "7", next: "", total: 0, rows: [] },
			{ revision: "7", next: "a".repeat(MAX_OPERATOR_CURSOR + 1), total: 0, rows: [] },
		]
	) {
		let refused = false;
		try {
			parseOperatorPage("trouble", wrong);
		} catch {
			refused = true;
		}
		assert(refused, `the page ${JSON.stringify(wrong).slice(0, 60)} was admitted`);
	}
});

Deno.test("a list read onward is shown once, whole, and stops where it is told to", async () => {
	for (const [pages, rows] of [[Infinity, 5], [2, 3]] as const) {
		const first = inventory(1, 5);
		const shown: number[] = [];
		let read = 0;
		await loadOperatorMore(first, "trouble", new Map(), {
			page: (state) => {
				read += 1;
				const { trouble, next, totals, revision } = inventory(state.trouble.length + 1, 5);
				return Promise.resolve({
					revision,
					next: next.trouble,
					total: totals.trouble,
					rows: trouble.slice(-1),
				});
			},
			shown: () => first,
			keep: (lists) => shown.push(lists.trouble.length),
			wanted: () => first,
			reread: () => Promise.reject(new Error("the pages belonged together")),
		}, () => read < pages);
		assertEquals(shown, [rows]);
	}
});

Deno.test("a list at its bound reads no further page", async () => {
	const full = inventory(MAX_OPERATOR_ROWS, MAX_OPERATOR_ROWS + 1);
	let reads = 0;
	const count = () => Promise.resolve(void (reads += 1));
	await loadOperatorMore(full, "trouble", new Map(), {
		page: count,
		shown: () => full,
		keep: () => reads += 1,
		wanted: () => full,
		reread: count,
	});
	assertEquals(reads, 0);
});

Deno.test("a room row says when the server named only some of its members", () => {
	const members = [{ nick: "amy", state: "" }, { nick: "bo", state: "away" }];
	assertEquals(operatorRoomWith(members, false), "with amy, bo (away)");
	assertEquals(operatorRoomWith(members, true), "with amy, bo (away), and more");
});
