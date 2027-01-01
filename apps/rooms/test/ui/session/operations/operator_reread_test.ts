// Which read owns the operator lists shown when a reread, a page asked for,
// and a search cross each other over a directory that may have changed.
import { assert, assertEquals } from "../../../support/assert.ts";
import { deferred } from "../../../support/viewer.ts";
import { fakeHandle, linkedWorkspace } from "../../../support/attached_link.ts";
import "../../../support/match_media.ts";
import { lossyOperations, operationsActs, RoomsTab } from "../../../support/operations.ts";
import { OPERATOR_CATEGORIES } from "../../../../lib/operator/vocabulary.ts";
import { operationSelection } from "../../../../web/ui/session/operations/operations_selection.ts";

const PAGE = 2;

/** A directory holding `held` trouble rows for every search, read two at a
 * time, each page cut after the row its cursor names. `left` of its first
 * rows have gone. `gate` holds the next answer back, and `after` runs before
 * each page is read from the directory. */
function operator(held: number) {
	const dir = {
		revision: 1,
		left: 0,
		pages: 0,
		gate: null as Promise<unknown> | null,
		refusePages: false,
		refuseLists: false,
		after: () => {},
		asks: [] as { since: string; answer(moved: string | null): void; refuse(error: Error): void }[],
	};
	const each = <T>(value: T) => Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, value]));
	const rows = (query: string, after: number) => {
		const from = Math.max(after, dir.left);
		return Array.from({ length: Math.min(PAGE, held - from) }, (_, at) => ({
			source: `${query}#${from + at}`,
			reason: "",
			count: 1,
		}));
	};
	const next = (after: number) => {
		const end = Math.max(after, dir.left) + PAGE;
		return end < held ? String(end) : null;
	};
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
					if (dir.refuseLists) throw new Error("lists refused");
					return {
						...each([]),
						trouble: rows(query, 0),
						revision: String(dir.revision),
						next: { ...each(null), trouble: next(0) },
						totals: { ...each(0), trouble: held - dir.left },
					};
				},
				operatorPage: async (_category: string, cursor: string, query: string) => {
					await heldBack();
					dir.pages += 1;
					if (dir.refusePages) throw new Error("page refused");
					dir.after();
					const after = Number(cursor);
					return {
						revision: String(dir.revision),
						rows: rows(query, after),
						next: next(after),
						total: held - dir.left,
					};
				},
				operatorChangedSince: (since: string) =>
					new Promise<string | null>((answer, refuse) => {
						dir.asks.push({ since, answer, refuse });
					}),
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
	const tab = new RoomsTab();
	const operations = operationsActs(tab, session);
	const shown = () => {
		const state = tab.store.get().operator;
		if (state == null) throw new Error("no operator inventory is shown");
		return state;
	};
	return {
		dir,
		operations,
		selection,
		shown,
		sources: () => shown().trouble.map((row) => row.source),
		noted: () => tab.store.get().trouble.map((row) => row.count),
	};
}

/** Lets the reads under way run until `reached`. */
async function when(reached: () => boolean): Promise<void> {
	for (let turn = 0; turn < 50 && !reached(); turn += 1) await new Promise((next) => setTimeout(next));
	if (!reached()) throw new Error("the reads under way never got there");
}
/** Waits until a read has taken the gate set for it. */
const taken = (dir: { gate: Promise<unknown> | null }) => when(() => dir.gate === null);

Deno.test("a page asked for of a directory that has not changed is one read", async () => {
	const { dir, operations, selection, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals([sources().length, dir.pages], [4, 1]);
});

Deno.test("a list that ends holding a row that left is read again, so its rows and their count agree", async () => {
	const { dir, operations, selection, shown, sources } = operator(6);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	dir.left = 1;
	dir.pages = 0;
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals(sources(), ["#1", "#2", "#3", "#4", "#5"]);
	assertEquals([shown().totals.trouble, shown().next.trouble, dir.pages], [5, null, 3]);
});

Deno.test("a last page that disagrees with its rows is not shown when the reread after it is refused", async () => {
	const { dir, operations, selection, shown, sources } = operator(6);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	dir.left = 1;
	// The press reads the last page, and every page of the reread is refused.
	dir.after = () => {
		dir.refusePages = true;
	};
	const refused = await operations.loadMoreOperator("trouble");
	assert(refused.includes("page refused"), `the press answered ${JSON.stringify(refused)}`);
	assertEquals([sources().length, shown().totals.trouble, shown().next.trouble != null], [4, 6, true]);
});

/** Loads every row of the directory `operator(held)` made. */
async function loadAll(
	{ operations, selection, shown }: Pick<ReturnType<typeof operator>, "operations" | "selection" | "shown">,
): Promise<void> {
	assertEquals(await operations.searchOperator(selection, ""), "");
	for (let page = 0; page < 8 && shown().next.trouble != null; page += 1) {
		assertEquals(await operations.loadMoreOperator("trouble"), "");
	}
	assertEquals(shown().next.trouble, null);
}

Deno.test("a row that leaves between two pages of a reread starts the reread again", async () => {
	const held = operator(6);
	const { dir, operations, selection, shown, sources } = held;
	await loadAll(held);
	dir.after = () => {
		dir.left = 1;
	};
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(sources(), ["#1", "#2", "#3", "#4", "#5"]);
	assertEquals([shown().totals.trouble, shown().next.trouble], [5, null]);
});

Deno.test("a directory that loses a row under every page is refused, and the rows shown stay", async () => {
	const held = operator(8);
	const { dir, operations, selection, shown, sources } = held;
	await loadAll(held);
	dir.after = () => {
		dir.left += 1;
	};
	const refused = await operations.searchOperator(selection, "");
	assert(refused.includes("kept changing"), `the reread answered ${JSON.stringify(refused)}`);
	assertEquals([sources().length, shown().totals.trouble], [8, 8]);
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

Deno.test("a page asked for survives a reread replacing the lists it was read for", async () => {
	const { dir, operations, selection, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const pageGate = deferred<void>();
	dir.gate = pageGate.promise;
	const more = operations.loadMoreOperator("trouble");
	await taken(dir);
	// The same search is read again while the page is out, and its lists
	// replace the ones the page continues.
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(sources().length, PAGE);
	pageGate.resolve();
	assertEquals(await more, "");
	assertEquals(sources().length, 2 * PAGE, "the reread that took over dropped the page asked for");
});

Deno.test("a page asked for survives another reread taking over the one that reads it", async () => {
	const { dir, operations, selection, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const pageGate = deferred<void>();
	dir.gate = pageGate.promise;
	const more = operations.loadMoreOperator("trouble");
	await taken(dir);
	// The lists are replaced while the page is out, so the page starts a
	// reread, and that reread is held at its first answer.
	assertEquals(await operations.searchOperator(selection, ""), "");
	const held = deferred<void>();
	dir.gate = held.promise;
	pageGate.resolve();
	await taken(dir);
	const taking = deferred<void>();
	dir.gate = taking.promise;
	const reread = operations.searchOperator(selection, "");
	await taken(dir);
	held.resolve();
	// The page's reread ends as the one that took it over does.
	taking.resolve();
	assertEquals(await more, "");
	assertEquals(await reread, "");
	assertEquals(sources().length, 2 * PAGE, "the reread that took over dropped the page asked for");
});

Deno.test("a search that a refused reread of the same lists took over is refused with it", async () => {
	const { dir, operations, selection, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	const held = deferred<void>();
	dir.gate = held.promise;
	const search = operations.searchOperator(selection, "");
	await taken(dir);
	dir.refusePages = true;
	const taking = await operations.searchOperator(selection, "");
	assert(taking.includes("page refused"), `the read that took over answered ${JSON.stringify(taking)}`);
	held.resolve();
	const refused = await search;
	assert(refused.includes("page refused"), `the search taken over answered ${JSON.stringify(refused)}`);
	assertEquals(sources().length, 4);
});

Deno.test("a search is refused with the read that took it over, whatever is read after", async () => {
	const { dir, operations, selection } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	const held = deferred<void>();
	dir.gate = held.promise;
	const search = operations.searchOperator(selection, "");
	await taken(dir);
	dir.refusePages = true;
	const taking = await operations.searchOperator(selection, "");
	assert(taking.includes("page refused"), `the read that took over answered ${JSON.stringify(taking)}`);
	dir.refusePages = false;
	assertEquals(await operations.searchOperator(selection, "other"), "");
	held.resolve();
	const refused = await search;
	assert(refused.includes("page refused"), `the search taken over answered ${JSON.stringify(refused)}`);
});

Deno.test("a search whose own read fails after a read of the same lists took over ends as that read did", async () => {
	const { dir, operations, selection, sources } = operator(4);
	const held = deferred<void>();
	dir.gate = held.promise;
	const search = operations.searchOperator(selection, "ada");
	await taken(dir);
	assertEquals(await operations.searchOperator(selection, "ada"), "");
	held.reject(new Error("answered too late"));
	assertEquals(await search, "", "rows on the page were said to be refused");
	assertEquals(sources(), ["ada#0", "ada#1"]);
});

Deno.test("a search hears the last of the reads that took its lists in turn", async () => {
	const { dir, operations, selection } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	const first = deferred<void>();
	dir.gate = first.promise;
	const search = operations.searchOperator(selection, "");
	await taken(dir);
	const second = deferred<void>();
	dir.gate = second.promise;
	const refresh = operations.refreshOpsCap("operator");
	await taken(dir);
	dir.refusePages = true;
	const last = await operations.searchOperator(selection, "");
	assert(last.includes("page refused"), `the last read answered ${JSON.stringify(last)}`);
	dir.refusePages = false;
	first.resolve();
	second.resolve();
	await refresh;
	const refused = await search;
	assert(refused.includes("page refused"), `the search taken over answered ${JSON.stringify(refused)}`);
});

Deno.test("a search is not refused by a read between it and the one that answered its lists", async () => {
	const { dir, operations, selection, sources } = operator(4);
	const first = deferred<void>();
	dir.gate = first.promise;
	const search = operations.searchOperator(selection, "ada");
	await taken(dir);
	const second = deferred<void>();
	dir.gate = second.promise;
	const refresh = operations.refreshOpsCap("operator");
	await taken(dir);
	assertEquals(await operations.searchOperator(selection, "ada"), "");
	second.reject(new Error("answered too late"));
	const [between] = await Promise.allSettled([refresh]);
	assertEquals(between.status, "rejected", "the read between kept its own ending");
	first.resolve();
	assertEquals(await search, "", "rows on the page were said to be refused");
	assertEquals(sources(), ["ada#0", "ada#1"]);
});

Deno.test("a search hears the read that took its lists while its own read is still out", async () => {
	const { dir, operations, selection, sources } = operator(4);
	const first = deferred<void>();
	dir.gate = first.promise;
	const search = operations.searchOperator(selection, "ada");
	await taken(dir);
	assertEquals(await operations.searchOperator(selection, "ada"), "");
	assertEquals(await search, "");
	assertEquals(sources(), ["ada#0", "ada#1"]);
	first.resolve();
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

Deno.test("a directory that changes under every read is still read to the depth its reader loaded", async () => {
	const { dir, operations, selection, shown, sources } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	dir.pages = 0;
	// Each page comes from a directory newer than the page before it.
	dir.after = () => dir.revision += 1;
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals([dir.pages, sources().length, shown().next.trouble], [1, 2 * PAGE, String(2 * PAGE)]);
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	assertEquals([dir.pages, sources().length], [2, 3 * PAGE]);
});

Deno.test("lists a reader has open are read again when their directory says they moved", async () => {
	const { dir, operations, selection, shown, sources } = operator(4);
	assertEquals(await operations.searchOperator(selection, "late"), "");
	assertEquals(dir.asks.length, 0, "lists no reader has open were followed");
	const close = operations.followOperator();
	await when(() => dir.asks.length === 1);
	assertEquals(dir.asks[0].since, "1");
	dir.revision = 2;
	dir.left = 2;
	dir.asks[0].answer("2");
	await when(() => shown().revision === "2");
	assertEquals([sources(), shown().search], [["late#2", "late#3"], "late"]);
	await when(() => dir.asks.length === 2);
	assertEquals(dir.asks[1].since, "2");
	close();
});

Deno.test("a reread no reader asked for holds nothing back, and a sweep that starts takes the lists from it", async () => {
	const { dir, operations, selection, shown } = operator(4);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const close = operations.followOperator();
	await when(() => dir.asks.length === 1);
	const gate = deferred<void>();
	dir.gate = gate.promise;
	dir.revision = 2;
	dir.asks[0].answer("2");
	await taken(dir);
	assertEquals(operations.operatorActivity.snapshot().reading, false, "the search box and sweeps were held");
	assert(operations.operatorActivity.beginSweep(), "a sweep was refused");
	gate.resolve();
	await new Promise((next) => setTimeout(next));
	await new Promise((next) => setTimeout(next));
	assertEquals(shown().revision, "1", "a read begun before the sweep replaced its lists");
	close();
	operations.operatorActivity.endSweep();
});

Deno.test("a reread no reader asked for keeps nothing once the lists stop being followed", async () => {
	const { dir, operations, selection, shown } = operator(4);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const close = operations.followOperator();
	await when(() => dir.asks.length === 1);
	const gate = deferred<void>();
	dir.gate = gate.promise;
	dir.revision = 2;
	dir.asks[0].answer("2");
	await taken(dir);
	close();
	gate.resolve();
	await new Promise((next) => setTimeout(next));
	await new Promise((next) => setTimeout(next));
	assertEquals(shown().revision, "1", "lists nobody followed were replaced");
	assertEquals(await operations.searchOperator(selection, ""), "");
	assertEquals(shown().revision, "2");
});

/** A directory followed with rows held past the first page, so each reread
 * reads a page. */
async function followedPastAPage() {
	const made = operator(8);
	assertEquals(await made.operations.searchOperator(made.selection, ""), "");
	assertEquals(await made.operations.loadMoreOperator("trouble"), "");
	const close = made.operations.followOperator();
	await when(() => made.dir.asks.length === 1);
	return { ...made, close };
}

Deno.test("a reread no reader asked for says its refusal in a notice", async () => {
	const { dir, noted, close } = await followedPastAPage();
	dir.refusePages = true;
	dir.revision = 2;
	dir.asks[0].answer("2");
	await when(() => noted().length === 1);
	close();
});

Deno.test("a reread no reader asked for says nothing of its refusal once a read took its lists", async () => {
	const { dir, operations, selection, noted, close } = await followedPastAPage();
	const gate = deferred<void>();
	dir.gate = gate.promise;
	dir.revision = 2;
	dir.asks[0].answer("2");
	await taken(dir);
	// A search takes the lists and ends, so nothing reads when the reread is refused.
	assertEquals(await operations.searchOperator(selection, ""), "");
	dir.refuseLists = true;
	gate.resolve();
	await new Promise((next) => setTimeout(next));
	await new Promise((next) => setTimeout(next));
	assertEquals(noted(), [], "a read that owned nothing said its refusal");
	close();
});

Deno.test("a directory that refuses to be followed is said in a notice", async () => {
	const { dir, operations, selection, noted } = operator(4);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const close = operations.followOperator();
	await when(() => dir.asks.length === 1);
	dir.asks[0].refuse(new Error("no such verb"));
	await when(() => noted().length === 1);
	close();
});

Deno.test("rows that Load more brings are followed at once", async () => {
	const { dir, operations, selection } = operator(8);
	assertEquals(await operations.searchOperator(selection, ""), "");
	const close = operations.followOperator();
	await when(() => dir.asks.length === 1);
	// A refused ask waits before the next, and lists shown end that wait.
	dir.asks[0].refuse(new Error("busy"));
	await new Promise((next) => setTimeout(next));
	assertEquals(dir.asks.length, 1);
	assertEquals(await operations.loadMoreOperator("trouble"), "");
	await when(() => dir.asks.length === 2);
	assertEquals(dir.asks[1].since, "1");
	close();
});
