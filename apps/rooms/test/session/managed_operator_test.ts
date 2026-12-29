// The operator inventory as the managed session reads, sweeps, and erases
// it: which search an act applies to, and which read owns the list shown.
import { assert, assertEquals } from "../assert.ts";
import { settle, until } from "../support/wait.ts";
import { deferred } from "../support/managed_viewer.ts";
import { fakeHandle, linkedWorkspace, unread } from "../support/managed_link.ts";
import "../support/match_media.ts";
import { managedSessionText } from "../../lib/text/managed_session.ts";
import { browserFailure } from "../support/browser_failure.ts";
import { operationSelection } from "../../web/ui/session/managed/operations_selection.ts";
import { operatorInventorySelectionChanged, operatorRoomUnfinished } from "../../lib/text/operation_answers.ts";
import {
	operatorSweepFilterRequired,
	operatorSweepSelectionChanged,
	operatorSweepUnsure,
	referencesRetiring,
	sweepConfirmation,
	sweepRefused,
} from "../../lib/text/operator.ts";
import { planChoice, planSweep } from "../../web/ui/ops/operator_retiring.ts";
import { LocalRefusal, refusalText } from "../../lib/text/failure.ts";
import { OPERATOR_CATEGORIES } from "../../lib/operator_vocabulary.ts";
import { createOperatorActivity } from "../../web/ui/session/operator_activity.ts";

import { lossyOperations, managedOperations, RoomsPage } from "../support/managed_operations.ts";

Deno.test("an operator sweep keeps its confirmed selection and refreshes separately from the receipt", async () => {
	const receipt = { retired: 1, remaining: 2, refused: "" };
	const refused = browserFailure(-12, "Denied", "access-denied");
	const notices: { source: string; error: unknown }[] = [];
	let batches = 0;
	let reads = 0;
	const { session, current } = lossyOperations([], {
		requestNow: () => {
			reads++;
			return Promise.reject(refused);
		},
		notices,
		actions: {
			operations: unread("operations"),
			replace: unread("replace"),
			run: (name, args) => {
				batches++;
				assertEquals(name, "operator");
				assertEquals(args, [
					JSON.stringify("held"),
					"retireMatching",
					"sessions",
					"room",
					"1",
					"references:membership",
				]);
				return Promise.resolve(receipt);
			},
		},
	});
	current.intent.operators = ["held"];
	const operations = managedOperations(new RoomsPage(), session);
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the test operator is held");
	const inventory = { selection, search: "room", filter: "references:membership" };
	const sweep = planSweep(operations.operatorReach, "sessions", inventory);
	assert(typeof sweep !== "string", "the presented session scope can be confirmed");
	assertEquals(await sweep.retireBatch(1), { ...receipt, next: "continue" });
	assertEquals(reads, 0);
	await sweep.refresh();
	assertEquals(reads, 1);
	assertEquals(notices.map((notice) => notice.source), [managedSessionText.changeUnread]);
	assert(notices[0].error === refused, "the late read failure remains a notice");
	current.intent.operators = ["replacement"];
	assertEquals(await sweep.retireBatch(1), operatorSweepSelectionChanged);
	assertEquals(planSweep(operations.operatorReach, "sessions", inventory), operatorSweepSelectionChanged);
	await sweep.refresh();
	assertEquals(reads, 1, "no refresh of the replacement operator");
	assertEquals(batches, 1, "no retirement on the replacement operator");
});

Deno.test("operator confirmation and sends use the effective search scope", async () => {
	const { session, current } = lossyOperations([], {
		actions: {
			operations: unread("operations"),
			replace: unread("replace"),
			run: (name, args) => {
				assertEquals(name, "operator");
				assertEquals(args, [
					JSON.stringify("held"),
					"retireMatching",
					"references",
					"\t\u0085 ",
					"1",
					"references:membership",
				]);
				return Promise.resolve({ retired: 1, remaining: 0, refused: "" });
			},
		},
	});
	current.intent.operators = ["held"];
	const operations = managedOperations(new RoomsPage(), session);
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the test operator is held");
	const inventory = { selection, search: "\t\u0085 ", filter: "references:membership" };
	assertEquals(planSweep(operations.operatorReach, "sessions", inventory), operatorSweepFilterRequired);
	assertEquals(
		planSweep(operations.operatorReach, "references", { ...inventory, filter: "" }),
		operatorSweepFilterRequired,
	);
	const sweep = planSweep(operations.operatorReach, "references", inventory);
	assert(typeof sweep !== "string", "a kind alone can constrain reference retirement");
	const confirmation = sweepConfirmation("references", inventory, 1, "Freed.");
	assert(
		confirmation.includes("every row your filter keeps, which is 1 right now"),
		"the copy names the filter",
	);
	assert(!confirmation.includes("matching “"), "whitespace does not narrow the scope");
	assertEquals(await sweep.retireBatch(1), { retired: 1, remaining: 0, refused: "", next: "done" });
	assertEquals(
		sweepRefused("One row stayed protected.", referencesRetiring, 3, 1),
		"Released 3 references. 1 left. One row stayed protected.",
	);
});

Deno.test("a non-reference sweep refreshes the entire operator filter", async () => {
	const link = linkedWorkspace("operator", []);
	const filters: unknown[][] = [];
	const pages: unknown[][] = [];
	let relink = () => {};
	let refuseRead = false;
	Object.assign(link.workspace, {
		custodyRecipe: () => Promise.resolve(null),
		operationsReader: () =>
			Promise.resolve({
				operatorSnapshot: (query: string, filter: string) => {
					filters.push([query, filter]);
					if (refuseRead) {
						refuseRead = false;
						return Promise.reject(browserFailure(-12, "Denied", "access-denied"));
					}
					return Promise.resolve({
						...Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, []])),
						revision: "0",
						next: Object.fromEntries(
							OPERATOR_CATEGORIES.map((category) => [category, category === "rooms" ? "32" : null]),
						),
						// The rooms went on past the first page, and have gone by the next.
						totals: Object.fromEntries(
							OPERATOR_CATEGORIES.map((category) => [category, category === "rooms" ? 40 : 0]),
						),
					});
				},
				operatorPage: (...args: unknown[]) => {
					pages.push(args);
					return Promise.resolve({ revision: "0", rows: [], next: null, total: 0 });
				},
				free() {},
			}),
	});
	const { session, current, sent } = lossyOperations([], {
		request: (call) => call(fakeHandle<Parameters<typeof call>[0]>(link.workspace)),
		requestNow: (call) => call(fakeHandle<Parameters<typeof call>[0]>(link.workspace)),
		onRelink: (listener) => {
			relink = listener;
			return () => {};
		},
	});
	current.intent.operators = ["held"];
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the test operator is held");
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	const sweep = planSweep(operations.operatorReach, "sessions", {
		selection,
		search: "room",
		filter: "references:membership",
	});
	assert(typeof sweep !== "string", "the session mutation has a text filter");
	await operations.searchOperator(selection, "room", "references:membership");
	assertEquals(await operations.loadMoreOperator("rooms"), "");
	assertEquals(
		pages,
		[["rooms", "32", "room", "references:membership"]],
		"a page is asked for under the whole filter",
	);
	assertEquals(operations.operatorActivity.beginSweep(), true);
	relink();
	await settle();
	assertEquals(filters, [["room", "references:membership"]], "relink does not refresh during the sweep");
	await sweep.refresh();
	operations.operatorActivity.endSweep();
	await settle();
	assertEquals(
		filters,
		[["room", "references:membership"], ["room", "references:membership"]],
		"the sweep's final read retains the reference filter",
	);
	assertEquals(operations.operatorActivity.beginSweep(), true);
	current.intent.operators = ["replacement"];
	assertEquals(
		await operations.searchOperator(selection, "room", "references:membership"),
		operatorInventorySelectionChanged,
	);
	assertEquals(
		await operations.runOperatorInventoryAction(selection, () => operations.revokeRoomLink("room", "1")),
		operatorInventorySelectionChanged,
	);
	assertEquals(sent, [], "the stale inventory cannot send a row action to its replacement");
	relink();
	assertEquals(page.projection.get().operator, null, "a relink clears the previous operator's stale inventory");
	assertEquals(
		await operations.runOperatorInventoryAction(selection, () => operations.revokeRoomLink("room", "1")),
		operatorInventorySelectionChanged,
		"an old rendered action is fenced even after the stale inventory clears",
	);
	await sweep.refresh();
	assertEquals(filters.length, 2, "the previous sweep cannot refresh the replacement while it holds admission");
	refuseRead = true;
	operations.operatorActivity.endSweep();
	await until(
		() => filters.length === 3 && !operations.operatorActivity.snapshot().reading,
		"the deferred read settles",
	);
	assertEquals(page.projection.get().operator, null, "the failed replacement read leaves no stale rows");
	await operations.refreshOpsCap("operator");
	assertEquals(page.projection.get().operator?.selection, operationSelection(current.intent, "operator"));
	assertEquals(
		filters,
		[["room", "references:membership"], ["room", "references:membership"], ["", ""], ["", ""]],
		"the deferred read and its retry both use an unfiltered replacement inventory",
	);
});

Deno.test("ticked rows go in batches, and one that stays does not stop the rest", async () => {
	const sent: unknown[] = [];
	const answers: (() => Promise<unknown>)[] = [];
	const { session, current } = lossyOperations([], {
		actions: {
			operations: unread("operations"),
			replace: unread("replace"),
			run: (_name, args) => {
				sent.push(args?.slice(1));
				const answer = answers.shift();
				return (answer ?? unread("an answer"))();
			},
		},
	});
	current.intent.operators = ["held"];
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the test operator is held");
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	const scope = { selection, search: "", filter: "" };
	const ticked = [["Garden", "1", "empty"], ["Shed", "4"], ["Pond", "2"]];
	const ticks = (category: "links" | "stewardships" = "links") => {
		const plan = planChoice(operations.operatorReach, category, scope, ticked);
		assert(typeof plan !== "string", "the lists are the selected link's");
		return plan;
	};
	// The act beside an empty room asks for the same protection as a tick.
	answers.push(() => Promise.resolve({ retired: 0, remaining: 0, refused: "Someone joined." }));
	assertEquals(await operations.retireOperatorRoom("stewardships", ticked[0]), "Someone joined.");
	assertEquals(sent.pop(), ["retireChosen", "stewardships", JSON.stringify([ticked[0]])]);
	// A room that went is no refusal on its row, and what it left is still said.
	const kept = "Room history cleanup requires restart.";
	answers.push(() => Promise.resolve({ retired: 1, remaining: 0, refused: kept }));
	assertEquals(await operations.retireOperatorRoom("stewardships", ticked[0]), "");
	assertEquals(page.projection.get().toasts.map(({ text }) => text), [operatorRoomUnfinished(kept)]);
	sent.pop();
	const plan = ticks();
	answers.push(
		() => Promise.resolve({ retired: 1, remaining: 0, refused: "Shed stays." }),
		() => Promise.resolve({ retired: 1, remaining: 0, refused: "" }),
	);
	assertEquals(await plan.retireBatch(2), { retired: 1, remaining: 2, refused: "Shed stays.", next: "continue" });
	assertEquals(await plan.retireBatch(2), { retired: 1, remaining: 1, refused: "", next: "done" });
	assertEquals(sent, [
		["retireChosen", "links", JSON.stringify(ticked.slice(0, 2))],
		["retireChosen", "links", JSON.stringify(ticked.slice(2))],
	]);
	// A room that is forgotten does not come back, so Stop has a place to end
	// the run after each one.
	const rooms = ticks("stewardships");
	for (const room of ticked) {
		answers.push(() => Promise.resolve({ retired: 1, remaining: 0, refused: "" }));
		await rooms.retireBatch(256);
		assertEquals(sent.at(-1), ["retireChosen", "stewardships", JSON.stringify([room])]);
	}
	// A directory that stopped partway would refuse the next batch the same way.
	answers.push(() => Promise.resolve({ retired: 0, remaining: 2, refused: "Storage is full." }));
	assertEquals(await ticks().retireBatch(2), {
		retired: 0,
		remaining: 3,
		refused: "Storage is full.",
		next: "blocked",
	});
	// The first room stays, the second goes but its history needs recovery.
	// The run must report the failure and stop before the third room.
	const partial = ticks("stewardships");
	const cleanup = "Room history cleanup requires restart.";
	answers.push(
		() => Promise.resolve({ retired: 0, remaining: 0, refused: "Garden changed." }),
		() => Promise.resolve({ retired: 1, remaining: 0, refused: cleanup }),
	);
	assertEquals(await partial.retireBatch(256), {
		retired: 0,
		remaining: 3,
		refused: "Garden changed.",
		next: "continue",
	});
	assertEquals(await partial.retireBatch(256), { retired: 1, remaining: 2, refused: cleanup, next: "blocked" });
	// The session cannot confirm two removals for one room.
	answers.push(() => Promise.resolve({ retired: 2, remaining: 0, refused: "" }));
	const invalid = refusalText(new LocalRefusal("change-unconfirmed"));
	assertEquals(await ticks("stewardships").retireBatch(256), operatorSweepUnsure(invalid));
	// An answer that was lost does not say that nothing went.
	answers.push(() => Promise.reject(new LocalRefusal("receipt-lost")));
	const lost = refusalText(new LocalRefusal("receipt-lost"));
	assertEquals(await ticks().retireBatch(2), operatorSweepUnsure(lost));
	const last = ticks();
	const before = sent.length;
	current.intent.operators = ["another"];
	assertEquals(await last.retireBatch(2), operatorSweepSelectionChanged);
	assertEquals(planChoice(operations.operatorReach, "stewardships", scope, ticked), operatorSweepSelectionChanged);
	assertEquals(sent.length, before, "rows ticked under another link are not sent");
});

Deno.test("a filter and a search each keep the other", async () => {
	const asked: string[][] = [];
	const link = linkedWorkspace("operator", []);
	const every = <T>(value: T) => Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, value]));
	Object.assign(link.workspace, {
		custodyRecipe: () => Promise.resolve(null),
		operationsReader: () =>
			Promise.resolve({
				operatorSnapshot: (...args: string[]) => {
					asked.push(args);
					return Promise.resolve({ ...every([]), revision: "0", next: every(null), totals: every(0) });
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
	assert(selection != null, "the test operator is held");
	const operations = managedOperations(new RoomsPage(), session);
	await Promise.all([
		operations.searchOperator(selection, "ada"),
		operations.searchOperator(selection, undefined, "rooms:-listed"),
	]);
	await operations.searchOperator(selection, "bo");
	assertEquals(asked.slice(-2), [["ada", "rooms:-listed"], ["bo", "rooms:-listed"]]);
});

Deno.test("operator inventory reads and sweeps cannot start over each other", async () => {
	const activity = createOperatorActivity();
	const first = deferred<string>();
	const second = deferred<string>();
	const one = activity.readInventory(() => first.promise);
	const two = activity.readInventory(() => second.promise);
	assertEquals(activity.beginSweep(), false, "outstanding reads hold the pane");
	first.resolve("first");
	assertEquals(await one, "first");
	assertEquals(activity.beginSweep(), false, "one outstanding read still holds the pane");
	second.resolve("second");
	assertEquals(await two, "second");
	assertEquals(activity.beginSweep(), true);
	assertEquals(await activity.readInventory(() => Promise.reject(new Error("unexpected read"))), undefined);
	activity.endSweep();
	assertEquals(await activity.readInventory(() => Promise.resolve("read after sweep")), "read after sweep");
});
