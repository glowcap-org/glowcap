// The operator inventory as the managed session reads, sweeps, and erases
// it: which search an act applies to, and which read owns the list shown.
import { assert, assertEquals } from "../assert.ts";
import { settle, until } from "../support/wait.ts";
import { deferred } from "../support/managed_viewer.ts";
import { linkedWorkspace, unread } from "../support/managed_link.ts";
import "../support/match_media.ts";
import { managedSessionText } from "../../lib/text/managed_session.ts";
import { browserFailure } from "../support/browser_failure.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { operationSelection } from "../../web/ui/session/managed/operations_selection.ts";
import {
	operatorInventorySelectionChanged,
	operatorSweepFilterRequired,
	operatorSweepSelectionChanged,
} from "../../lib/text/operation_answers.ts";
import { referencesSweepSubject, sweepConfirmation, sweepRefused } from "../../lib/text/ops.ts";
import { operatorForgetReceiptInvalid } from "../../lib/text/operator.ts";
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
				assertEquals(args, [JSON.stringify("held"), "retireMatching", "sessions", "room", "1"]);
				return Promise.resolve(receipt);
			},
		},
	});
	current.intent.operators = ["held"];
	const operations = managedOperations(new RoomsPage(), session);
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the test operator is held");
	const inventory = { selection, search: "room", referenceKind: "line" } as const;
	const sweep = operations.prepareOperatorSweep("sessions", inventory);
	assert(typeof sweep !== "string", "the presented session scope can be confirmed");
	assertEquals(sweep.referenceKind, null, "the reference filter does not constrain session retirement");
	assertEquals(await sweep.retireBatch(1), receipt);
	assertEquals(reads, 0);
	await sweep.refresh();
	assertEquals(reads, 1);
	assertEquals(notices.map((notice) => notice.source), [managedSessionText.changeUnread]);
	assert(notices[0].error === refused, "the late read failure remains a notice");
	current.intent.operators = ["replacement"];
	assertEquals(await sweep.retireBatch(1), operatorSweepSelectionChanged);
	assertEquals(operations.prepareOperatorSweep("sessions", inventory), operatorSweepSelectionChanged);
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
				assertEquals(args, [JSON.stringify("held"), "retireMatching", "references", "\t\u0085 ", "1", "line"]);
				return Promise.resolve({ retired: 1, remaining: 0, refused: "" });
			},
		},
	});
	current.intent.operators = ["held"];
	const operations = managedOperations(new RoomsPage(), session);
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the test operator is held");
	const inventory = { selection, search: "\t\u0085 ", referenceKind: "line" } as const;
	assertEquals(operations.prepareOperatorSweep("sessions", inventory), operatorSweepFilterRequired);
	assertEquals(
		operations.prepareOperatorSweep("references", { ...inventory, referenceKind: null }),
		operatorSweepFilterRequired,
	);
	const sweep = operations.prepareOperatorSweep("references", inventory);
	assert(typeof sweep !== "string", "a kind alone can constrain reference retirement");
	const confirmation = sweepConfirmation(sweep.search, sweep.referenceKind, 1, referencesSweepSubject, "Freed.");
	assert(confirmation.includes("1 reference matching the kind “Direct messages”"), "the copy names the filter");
	assert(!confirmation.includes("the search"), "whitespace does not narrow the scope");
	assertEquals(await sweep.retireBatch(1), { retired: 1, remaining: 0, refused: "" });
	assertEquals(
		sweepRefused("One row stayed protected.", "Released", 3, referencesSweepSubject),
		"One row stayed protected. Released 3 references.",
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
				operatorSnapshot: (query: string, kind: unknown) => {
					filters.push([query, kind]);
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
	const sweep = operations.prepareOperatorSweep(
		"sessions",
		{ selection, search: "room", referenceKind: "line" },
	);
	assert(typeof sweep !== "string", "the session mutation has a text filter");
	await operations.searchOperator(selection, "room", "line");
	assertEquals(await operations.loadMoreOperator("rooms"), "");
	assertEquals(pages, [["rooms", "32", "room", null]], "a non-reference page is not narrowed by reference kind");
	assertEquals(operations.operatorActivity.beginSweep(), true);
	relink();
	await settle();
	assertEquals(filters, [["room", "line"]], "relink does not refresh during the sweep");
	await sweep.refresh();
	operations.operatorActivity.endSweep();
	await settle();
	assertEquals(filters, [["room", "line"], ["room", "line"]], "the sweep's final read retains the reference filter");
	assertEquals(operations.operatorActivity.beginSweep(), true);
	current.intent.operators = ["replacement"];
	assertEquals(await operations.searchOperator(selection, "room", "line"), operatorInventorySelectionChanged);
	assertEquals(
		await operations.runOperatorInventoryAction(selection, () => operations.revokeRoomLink("room")),
		operatorInventorySelectionChanged,
	);
	assertEquals(sent, [], "the stale inventory cannot send a row action to its replacement");
	relink();
	assertEquals(page.projection.get().operator, null, "a relink clears the previous operator's stale inventory");
	assertEquals(
		await operations.runOperatorInventoryAction(selection, () => operations.revokeRoomLink("room")),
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
		[["room", "line"], ["room", "line"], ["", null], ["", null]],
		"the deferred read and its retry both use an unfiltered replacement inventory",
	);
});

Deno.test("a confirmed erase retains its partial receipt through deferred refresh", async () => {
	const result = deferred<unknown>();
	let reply = result.promise;
	const link = linkedWorkspace("operator", []);
	Object.assign(link.workspace, {
		custodyRecipe: () => Promise.resolve(null),
		operationsReader: () =>
			Promise.resolve({
				operatorSnapshot: () =>
					Promise.resolve({
						...Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, []])),
						revision: "0",
						next: Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, null])),
						totals: Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, 0])),
					}),
				free() {},
			}),
	});
	let reads = 0;
	let relink = () => {};
	const { session, current } = lossyOperations([], {
		request: (call) => call(fakeHandle<Parameters<typeof call>[0]>(link.workspace)),
		requestNow: (call) => {
			reads += 1;
			assert(page.projection.get().operatorForgetReceipt?.answer != null, "receipt precedes the final read");
			return call(fakeHandle<Parameters<typeof call>[0]>(link.workspace));
		},
		onRelink: (listener) => {
			relink = listener;
			return () => {};
		},
		actions: {
			operations: unread("operations"),
			replace: unread("replace"),
			run: () => reply,
		},
	});
	current.intent.operators = ["held"];
	const selection = operationSelection(current.intent, "operator");
	assert(selection !== null, "the test operator is held");
	const scope = { selection, search: "garden", referenceKind: null };
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	await operations.searchOperator(selection, scope.search);
	const preview = {
		selection: "a".repeat(64),
		rooms: [{ name: "Garden", label: "Garden" }, { name: "Garden Shed", label: "Garden Shed" }],
	};
	const erasing = operations.forgetMatchingRooms(scope, preview);
	assertEquals(page.projection.get().operatorForgetReceipt, { scope, answer: null });
	await operations.refreshOpsCap("operator");
	relink();
	const answer = { retired: 1, remaining: 1, refused: "A room changed after confirmation." };
	result.resolve(answer);
	await erasing;
	assertEquals(reads, 1);
	assertEquals(page.projection.get().operatorForgetReceipt, { scope, answer });
	assertEquals(page.projection.get().operator?.search, scope.search);
	for (const invalid of [null, { ...answer, retired: 33 }, { ...answer, remaining: 0 }, { ...answer, refused: "" }]) {
		reply = Promise.resolve(invalid);
		await operations.forgetMatchingRooms(scope, preview);
		assertEquals(page.projection.get().operatorForgetReceipt, { scope, answer: operatorForgetReceiptInvalid });
		assertEquals(operations.operatorActivity.snapshot().sweeping, false);
	}
	assertEquals(reads, 1, "malformed receipts do not claim success or refresh the inventory");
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
