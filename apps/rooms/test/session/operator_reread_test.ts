// Which read owns the operator lists shown when a reread, a page asked for,
// and a search cross each other over a directory that may have changed.
import { assert, assertEquals } from "../assert.ts";
import { deferred } from "../support/managed_viewer.ts";
import { fakeHandle, linkedWorkspace } from "../support/managed_link.ts";
import "../support/match_media.ts";
import { lossyOperations, managedOperations, RoomsPage } from "../support/managed_operations.ts";
import { OPERATOR_CATEGORIES } from "../../lib/operator_vocabulary.ts";
import { operationSelection } from "../../web/ui/session/managed/operations_selection.ts";

const PAGE = 2;

/** A directory holding `held` trouble rows for every search, read two at a
 * time. `gate` holds the next answer back, and `after` runs before each page
 * is read from the directory. */
function operator(held: number) {
	const dir = {
		revision: 1,
		pages: 0,
		gate: null as Promise<unknown> | null,
		refusePages: false,
		after: () => {},
	};
	const each = <T>(value: T) => Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, value]));
	const rows = (query: string, from: number) =>
		Array.from({ length: Math.min(PAGE, held - from) }, (_, at) => ({
			source: `${query}#${from + at}`,
			reason: "",
			count: 1,
		}));
	const heldBack = async () => {
		const gate = dir.gate;
		dir.gate = null;
		await gate;
	};
	const link = linkedWorkspace("operator", []);
	Object.assign(link.workspace, {
		custodyRecipe: () => Promise.resolve(null),
		operationsReader: () =>
			Promise.resolve({
				operatorSnapshot: async (query: string) => {
					await heldBack();
					return {
						...each([]),
						trouble: rows(query, 0),
						revision: String(dir.revision),
						next: { ...each(null), trouble: PAGE < held ? PAGE : null },
						totals: { ...each(0), trouble: held },
					};
				},
				operatorPage: async (_category: string, cursor: string, query: string) => {
					await heldBack();
					dir.pages += 1;
					if (dir.refusePages) throw new Error("page refused");
					dir.after();
					const from = Number(cursor);
					const page = {
						revision: String(dir.revision),
						rows: rows(query, from),
						next: from + PAGE < held ? from + PAGE : null,
						total: held,
					};
					return page;
				},
				free() {},
			}),
	});
	const { session, current } = lossyOperations([], {
		request: (call) => call(fakeHandle<Parameters<typeof call>[0]>(link.workspace)),
		requestNow: (call) => call(fakeHandle<Parameters<typeof call>[0]>(link.workspace)),
	});
	current.intent.operators = ["held"];
	const selection = operationSelection(current.intent, "operator");
	if (selection == null) throw new Error("the test operator is not held");
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	const shown = () => {
		const state = page.projection.get().operator;
		if (state == null) throw new Error("no operator inventory is shown");
		return state;
	};
	return { dir, operations, selection, shown, sources: () => shown().trouble.map((row) => row.source) };
}

/** Lets the reads under way run until `reached`. */
async function when(reached: () => boolean): Promise<void> {
	for (let turn = 0; turn < 50 && !reached(); turn += 1) await new Promise((next) => setTimeout(next));
	if (!reached()) throw new Error("the reads under way never got there");
}
/** Waits until a read has taken the gate set for it. */
const taken = (dir: { gate: Promise<unknown> | null }) => when(() => dir.gate === null);

Deno.test("a page asked for after the directory changed is read with the list, one page deeper", async () => {
	const { dir, operations, selection, shown, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals([sources().length, shown().revision === 1n], [4, true]);
	dir.revision = 2;
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals([sources().length, shown().revision === 2n], [6, true]);
});

Deno.test("a page of the search before does not take the list from the search asked since", async () => {
	const { dir, operations, selection, shown } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const pageGate = deferred<void>();
	dir.gate = pageGate.promise;
	const more = operations.loadMoreOperator("trouble");
	await taken(dir);
	const searchGate = deferred<void>();
	dir.gate = searchGate.promise;
	dir.revision = 2;
	const search = operations.searchOperator(selection, "plans");
	await taken(dir);
	pageGate.resolve();
	assertEquals(await more, "");
	searchGate.resolve();
	assertEquals(await search, "");
	assertEquals([shown().search, shown().trouble[0]?.source], ["plans", "plans#0"]);
});

Deno.test("a page asked for survives another reread taking over the read that fetches it", async () => {
	const { dir, operations, selection, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	// The page comes back from the changed directory, and the reread it
	// starts is held at its first answer.
	const held = deferred<void>();
	let armed = false;
	dir.after = () => {
		dir.after = () => {};
		dir.revision = 2;
		dir.gate = held.promise;
		armed = true;
	};
	const more = operations.loadMoreOperator("trouble");
	await when(() => armed);
	await taken(dir);
	const taking = deferred<void>();
	dir.gate = taking.promise;
	const reread = operations.searchOperator(selection, "");
	await taken(dir);
	held.resolve();
	assertEquals(await more, "");
	taking.resolve();
	assertEquals(await reread, "");
	assertEquals(sources().length, 4, "the reread that took over dropped the page asked for");
});

Deno.test("a reread whose page is refused leaves the rows shown and says why", async () => {
	const { dir, operations, selection, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	dir.refusePages = true;
	const refused = await operations.searchOperator(selection, "");
	assert(refused.includes("page refused"), `the reread answered ${JSON.stringify(refused)}`);
	assertEquals(sources().length, 4, "the rows the reader loaded were taken away");
	dir.refusePages = false;
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(sources().length, 4, "the next reread forgot the depth its reader loaded");
});

Deno.test("a directory that changes under every read cuts the lists back to a first page and says so", async () => {
	const { dir, operations, selection, shown, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	dir.pages = 0;
	// Each page comes from a directory newer than the first page before it.
	dir.after = () => dir.revision += 1;
	assertEquals(await operations.searchOperator(selection, ""), "");
	// The first page of the last start: one list, marked, with the rest to load.
	assertEquals(
		[dir.pages, sources().length, String(shown().revision), String(shown().next.trouble), shown().cut],
		[3, PAGE, "3", String(PAGE), ["trouble"]],
	);
	// Load more over the same directory ends the same way.
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals([sources().length, shown().cut], [PAGE, ["trouble"]]);
	dir.after = () => {};
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals([sources().length, shown().cut], [2 * PAGE, []]);
});
