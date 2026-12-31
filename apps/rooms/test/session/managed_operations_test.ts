// Loaded inventories must follow exact custody and the latest requested query.
import "../support/match_media.ts";
import { ManagedReads } from "../../web/ui/session/managed/link/reads.ts";
import { assert, assertEquals } from "../assert.ts";
import { deferred, heldRoom, snapshot, viewer } from "../support/managed_viewer.ts";
import {
	actionSession,
	closed,
	fakeHandle,
	oneLink,
	oneLinkDoor,
	ownerEntry,
	unread,
} from "../support/managed_link.ts";
import { settle } from "../support/wait.ts";
import { browserFailure } from "../support/browser_failure.ts";
import { LocalRefusal, refusalText } from "../../lib/text/failure.ts";
import { OPERATOR_CATEGORIES } from "../../lib/operator_vocabulary.ts";
import type { OperationsSession } from "../../web/ui/session/managed/operations/operations.ts";
import { operationSelection } from "../../web/ui/session/managed/operations/operations_selection.ts";
import type { ManagedEffects } from "../../web/ui/session/managed/changes/effects.ts";
import { ManagedActions } from "../../web/ui/session/managed/actions.ts";
import type { ManagedNavigation } from "../../web/ui/session/managed/navigation.ts";
import type { ManagedDrafts } from "../../web/ui/session/managed/lines/drafts.ts";
import type { ManagedOpenings } from "../../web/ui/session/managed/rooms/openings.ts";
import type { ManagedOperation } from "../../web/ui/session/managed/changes/operation.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";

const { RoomsPage } = await import("../../web/ui/page.ts");
const { managedOperations } = await import("../../web/ui/session/managed/operations/operations.ts");
const { ManagedProjection } = await import("../../web/ui/session/managed/projection.ts");
const { presentationFiles } = await import("../../web/ui/session/managed/lines/files.ts");
const store = await import("../../web/ui/store.ts");
const { formatOpsBundle } = await import("../../web/ui/ops/bundle.ts");

Deno.test("Operations acquisition keeps every refusal and commits no partial bundle", async () => {
	const current = snapshot();
	const before = JSON.stringify(current);
	let preparations = 0;
	const session = viewer({
		snapshot: () => Promise.resolve(current),
		prepareOperationsAcquisition: (raw: string) => {
			preparations++;
			assertEquals(JSON.parse(raw).length, 2);
			return Promise.resolve({
				status: "refused",
				failures: [
					{ capability: "listeners", reason: "unknown swissnum", advice: "Use ROOMS-ADMIN-LISTENERS." },
					{ capability: "diagnostics", reason: "peer unavailable", advice: null },
				],
			});
		},
	});
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	try {
		const requested = formatOpsBundle(
			new Map([
				["listeners", "ocapn://peer.tcp/s/c3RhbGU"],
				["diagnostics", "ocapn://peer.tcp/s/bWlzc2luZw"],
			]),
		);
		const result = await operations.replaceOpsBundle(requested);
		assertEquals(result.bundle, "");
		assertEquals(result.failures.map((row) => row.capability), ["listeners", "diagnostics"]);
		assert(result.failures[0].reason.includes("ROOMS-ADMIN-LISTENERS"), "repair advice was lost");
		assert(result.failures[0].reason.includes("unknown swissnum"), "wire refusal was lost");
		assert(result.failures[1].reason.includes("peer unavailable"), "unknown failure was lost");
		const trouble = page.projection.get().trouble;
		assertEquals(trouble.map((row) => row.source), ["Inspect this server", "Administer listeners"]);
		assertEquals(trouble.map((row) => row.reason), result.failures.map((row) => row.reason).toReversed());
		assertEquals(preparations, 1);
		assertEquals(JSON.stringify(current), before);
		assertEquals(session.actions.pending, []);
	} finally {
		await session.close();
	}
});

Deno.test("membership snapshots preserve journal history and report changed or recurring failures", async () => {
	const { membershipStatus } = await import("../../web/ui/session/managed/rooms/membership_status.ts");
	const { dirId } = await import("../../web/ui/rooms/directory.ts");
	const page = new RoomsPage();
	store.openDir(page.projection, dirId("same"), "ocapn://peer.tcp");
	store.noteTrouble(page.projection, "Inspect this server", "original import refusal");
	const reports: unknown[] = [];
	const status = membershipStatus(page.projection, (source, error) => {
		reports.push(error);
		store.noteTrouble(page.projection, source, String(error));
	});
	const failures = [
		{ target: { kind: "room", id: "same" }, reason: "room unavailable" },
		{ target: { kind: "directory", id: "same" }, reason: "directory unavailable" },
	];
	for (let update = 0; update < 80; update++) {
		status({ failures: structuredClone(failures), sourceFailure: "source unavailable" });
	}
	assertEquals(reports.length, 3);
	assert(
		page.projection.get().trouble.some((row) => row.reason === "original import refusal"),
		"unchanged membership failures evicted the original import refusal",
	);
	assertEquals(page.projection.get().dirs.get(dirId("same"))?.session, "disconnected");
	status({ failures: [failures[0], { ...failures[1], reason: "directory refused" }] });
	const refusal = reports.at(-1);
	assert(refusal instanceof Error, "membership reports preserve the projected error");
	assertEquals(refusal.message, "directory refused");
	status({});
	status({ failures, sourceFailure: "source unavailable" });
	assertEquals(reports.length, 7);
});

Deno.test("operations possession follows custody and replacement clears the old inventory", () => {
	const page = new RoomsPage();
	const current = snapshot();
	// The projection reads most of the session, so it stands in for the whole class.
	const session = fakeHandle<ManagedRoomsSession>({
		reads: new ManagedReads(),
		current,
		effects: fakeHandle<ManagedEffects>({
			cancelledConversations: [],
			standingVersion: "",
			roomStandingPending: () => false,
			standing: (_name: string, _target: string | null, accepted: string | null) => accepted,
		}),
		access: { status: "active" },
		pending: [],
		pendingOperations: [],
		recoverable: [],
		actions: fakeHandle<ManagedActions>({ pending: [], recoverable: [], cancelledConversations: [] }),
		openings: fakeHandle<ManagedOpenings>({ underWay: new Map() }),
		navigation: fakeHandle<ManagedNavigation>({}),
		drafts: fakeHandle<ManagedDrafts>({ retireAbsent: () => false }),
	});
	const files = presentationFiles(page.projection);
	const projection = new ManagedProjection(page, session, files, () => {}, () => {});
	const apply = () => {
		current.revision = String(Number(current.revision) + 1);
		projection.apply();
	};
	try {
		current.intent.operations = [{ kind: "listeners", handle: { role: "operations", key: "original" } }];
		apply();
		assertEquals(page.projection.get().opsHeld.listeners, true);
		assertEquals(page.projection.get().listeners, null);
		store.setListeners(page.projection, []);
		apply();
		assertEquals(page.projection.get().listeners, []);
		current.intent.operations[0].handle.key = "replacement";
		const read = page.projection.get().opsSelections.listeners;
		store.setOpsRefused(page.projection, "listeners", "the old link was refused");
		apply();
		assertEquals(page.projection.get().listeners, null);
		assertEquals(page.projection.get().opsHeld.listeners, true);
		assertEquals(page.projection.get().opsRefused.listeners, undefined, "the old link's refusal goes with it");
		assert(page.projection.get().opsSelections.listeners !== read, "the open pane reads through the new link");
		current.intent.operations = [];
		apply();
		assertEquals(page.projection.get().opsHeld.listeners, false);
	} finally {
		files.close();
	}
});

const LATE = (["replace", "drop", "newer"] as const).flatMap((change) =>
	[false, true].map((refused) => ({ change, refused }))
);
/** A session that only reads its operations, through `door`. */
function readingOperations(
	current: ReturnType<typeof snapshot>,
	door: Parameters<typeof oneLinkDoor>[0],
	overrides: Partial<OperationsSession> = {},
): OperationsSession {
	return {
		...oneLinkDoor(door),
		reads: new ManagedReads(),
		current,
		candidateBeforeSending: unread("candidateBeforeSending"),
		...ownerEntry({ current }),
		readBeforeSending: unread("readBeforeSending"),
		subscribe: unread("subscribe"),
		actions: { operations: unread("operations"), replace: unread("replace"), run: unread("run") },
		...overrides,
	};
}

for (const { change, refused } of LATE) {
	Deno.test(`managed inventory drops ${refused ? "a refusal" : "an answer"} after ${change}`, async () => {
		const current = snapshot();
		current.intent.operations = [{ kind: "listeners", handle: { role: "operations", key: "original" } }];
		const first = deferred<unknown[]>();
		const second = deferred<unknown[]>();
		let reads = 0;
		let freed = 0;
		const session = readingOperations(current, {
			operationsReader: () => {
				const answer = reads++ === 0 ? first : second;
				return Promise.resolve({ snapshot: () => answer.promise, free: () => freed++ });
			},
		});
		const page = new RoomsPage();
		const operations = managedOperations(page, session);
		const old = operations.refreshOpsCap("listeners");
		if (change === "replace") current.intent.operations[0].handle.key = "replacement";
		else if (change === "drop") current.intent.operations = [];
		else {
			const latest = operations.refreshOpsCap("listeners");
			second.resolve([]);
			await latest;
		}
		if (refused) first.reject(new Error("unknown swissnum"));
		else first.resolve([{ id: 1 }]);
		await Promise.allSettled([old]);
		assertEquals(page.projection.get().listeners, change === "newer" ? [] : null);
		assertEquals(page.projection.get().opsRefused.listeners, undefined, "an old refusal is not the pane's news");
		assertEquals(freed, change === "newer" ? 2 : 1);
	});
}

Deno.test("a pane keeps why its newest read was refused until one lands", async () => {
	const current = snapshot();
	current.intent.operations = [{ kind: "listeners", handle: { role: "operations", key: "held" } }];
	const lost = new Error("link lost");
	const answers: (() => Promise<unknown>)[] = [
		() => Promise.reject(new Error("unknown swissnum")),
		() => Promise.reject(lost),
		() => Promise.resolve([{ id: 1 }]),
	];
	const session = readingOperations(current, {
		operationsReader: () => Promise.resolve({ snapshot: () => answers.shift()!(), free() {} }),
	}, { linkEnded: (error: unknown) => error === lost });
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	const said = () => page.projection.get().opsRefused.listeners ?? "";
	await Promise.allSettled([operations.refreshOpsCap("listeners")]);
	const why = said();
	assert(why !== "", "a refused first read says why instead of loading forever");
	await Promise.allSettled([operations.refreshOpsCap("listeners")]);
	assertEquals(said(), why, "a read the link ended has the link's notice and adds nothing here");
	await operations.refreshOpsCap("listeners");
	assertEquals(said(), "", "an answer takes the refusal down");
	assertEquals(page.projection.get().listeners, [{ id: 1 }]);
});

Deno.test("a refused operator search answers its own field and leaves the pane unmarked", async () => {
	const current = snapshot();
	current.intent.operators = ["held"];
	const session = readingOperations(current, {
		operationsReader: () => Promise.reject(new Error("unknown swissnum")),
	}, { linkEnded: () => false });
	const page = new RoomsPage();
	const operations = managedOperations(page, session);
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the operator link is held");
	const why = await operations.searchOperator(selection, "bob");
	assert(why !== "", "the search field gets the refusal");
	assertEquals(page.projection.get().opsRefused, {}, "the pane keeps what it showed, unmarked");
});

/** An operator page over a directory that holds nothing. Each read waits for
 * its turn in `answers`, or answers at once without one, and `asked` says what
 * each read searched for. */
function searchedOperator(act: (args: unknown[]) => Promise<unknown> = unread("run")) {
	const current = snapshot();
	current.intent.operators = ["held"];
	const asked: string[] = [];
	const answers: Promise<void>[] = [];
	const every = <T>(value: T) => Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, value]));
	const door = oneLinkDoor({
		custodyRecipe: () => Promise.resolve(null),
		operationsReader: () =>
			Promise.resolve({
				operatorSnapshot: async (query: string) => {
					asked.push(query);
					await answers.shift();
					return { ...every([]), revision: "1", next: every(null), totals: every(0) };
				},
				free() {},
			}),
	});
	const session = readingOperations(current, {}, {
		...door,
		linkEnded: () => false,
		linkTells: () => false,
		actions: {
			operations: unread("operations"),
			replace: unread("replace"),
			run: ((_name: string, args: unknown[]) => act(args)) as unknown as OperationsSession["actions"]["run"],
		},
		...ownerEntry({ current, requestNow: door.request }),
	});
	const page = new RoomsPage();
	const selection = operationSelection(current.intent, "operator");
	assert(selection != null, "the operator link is held");
	const shown = () => page.projection.get().operator?.search;
	return { operations: managedOperations(page, session), selection, asked, answers, shown };
}

Deno.test("an act on one operator row keeps the search that found it", async () => {
	const f = searchedOperator(() => Promise.resolve(null));
	await f.operations.searchOperator(f.selection, "ada");
	assertEquals(await f.operations.revokeNick("ada", "one"), "");
	assertEquals([f.asked, f.shown()], [["ada", "ada"], "ada"]);
});

Deno.test("a reread while a search is on its way asks for that search", async () => {
	const f = searchedOperator();
	await f.operations.refreshOpsCap("operator");
	const [searched, reread, last] = [deferred<void>(), deferred<void>(), deferred<void>()];
	f.answers.push(searched.promise, reread.promise, last.promise);
	const search = f.operations.searchOperator(f.selection, "ada");
	await settle();
	const refresh = f.operations.refreshOpsCap("operator");
	await settle();
	searched.resolve();
	await settle();
	const again = f.operations.refreshOpsCap("operator");
	await settle();
	reread.resolve();
	last.resolve();
	// The search ends as the reread that took it over does.
	assertEquals(await search, "");
	await Promise.all([refresh, again]);
	assertEquals([f.asked, f.shown()], [["", "ada", "ada", "ada"], "ada"]);
});

Deno.test("a deployment request says whether the host may still have it", async () => {
	const answers: [error: unknown, unanswered: boolean][] = [
		[new Error("The deployment changed before this was sent. Check the latest report."), false],
		[new LocalRefusal("not-sent"), false],
		[new LocalRefusal("change-unconfirmed"), true],
		[closed(), true],
	];
	for (const [error, unanswered] of answers) {
		const f = searchedOperator(() => Promise.reject(error));
		assertEquals(await f.operations.requestDeployment("{}"), { why: refusalText(error), unanswered });
	}
	assertEquals(await searchedOperator(() => Promise.resolve(null)).operations.requestDeployment("{}"), null);
});

Deno.test("either link reads the deployment report, and only an operator link asks for a repair", async () => {
	const diagnostics = {
		kind: "diagnostics",
		handle: { role: "operation", key: "inspect" },
	} as NonNullable<ReturnType<typeof snapshot>["intent"]["operations"]>[number];
	const holding = (operators: string[]) => {
		const current = snapshot();
		current.intent.operators = operators;
		current.intent.operations = [diagnostics];
		const read: (string | undefined)[] = [];
		const ran: unknown[] = [];
		const door = oneLinkDoor({
			operationsReader: (_coordinate: string, kind?: string) => {
				read.push(kind);
				return Promise.resolve({ deploymentSnapshot: () => Promise.resolve("report"), free() {} });
			},
		});
		const session = readingOperations(current, {}, {
			...door,
			linkEnded: () => false,
			linkTells: () => false,
			actions: {
				operations: unread("operations"),
				replace: unread("replace"),
				run: ((name: string) => {
					ran.push(name);
					return Promise.resolve(null);
				}) as unknown as OperationsSession["actions"]["run"],
			},
			...ownerEntry({ current, requestNow: door.request }),
		});
		return { operations: managedOperations(new RoomsPage(), session), read, ran };
	};
	const looks = holding([]);
	assertEquals(await looks.operations.deploymentSnapshot(), "report");
	assertEquals(looks.read, ["diagnostics"]);
	const refused = await Promise.try(() => looks.operations.requestDeployment("{}")).catch((error) => error);
	assert(refused instanceof LocalRefusal, "a diagnostics link asked for a repair");
	assertEquals(looks.ran, []);
	const acts = holding(["held"]);
	assertEquals(await acts.operations.deploymentSnapshot(), "report");
	assertEquals(acts.read, [undefined]);
});

Deno.test("peering publication and revoke update the pane from its held leases", async () => {
	const current = snapshot();
	current.intent.directories.push({
		id: "foreign",
		access: "directory-access",
		home: false,
		nick: "ada",
		nickAllocation: "exact",
		standing: null,
	});
	current.intent.conversations.push(
		heldRoom({
			id: "source-room",
			directory: "foreign",
			name: "annex",
			source: "source",
			access: "room-access",
			reconnect: "requested",
		}),
	);
	current.intent.operations = [{ kind: "peering", handle: { role: "operations", key: "publisher" } }];
	const page = new RoomsPage();
	const sent: [string, string[]][] = [];
	let phase = "publishing";
	let unreached = false;
	const unreachable = browserFailure(-12, "ExporterUnreachable", "peer-unreachable");
	const door = oneLinkDoor({
		// No durable address, so the pane governs no directory it can name.
		custodyRecipe: () => Promise.resolve(null),
		publicationReady: (lease: string) => {
			assertEquals(JSON.parse(lease), { role: "publicationLease", key: "exact-lease" });
			// Until the directory answers, the row says it is still publishing.
			assertEquals(page.projection.get().peering?.publications.map((row) => row.phase), ["publishing"]);
			if (unreached) return Promise.reject(unreachable);
			phase = "live";
			return Promise.resolve();
		},
		peeringSnapshot: () =>
			Promise.resolve(current.intent.peering.map((row) => ({
				id: row.id,
				name: row.name,
				source: row.directory,
				phase,
			}))),
	});
	// The projection reads most of the session, so it stands in for the whole class.
	const session = fakeHandle<ManagedRoomsSession>({
		reads: new ManagedReads(),
		current,
		effects: fakeHandle<ManagedEffects>({
			standingVersion: "",
			roomStandingPending: () => false,
			cancelledConversations: [],
			standing: (_name: string, _target: string | null, accepted: string | null) => accepted,
		}),
		access: { status: "active" },
		pending: [],
		pendingOperations: [],
		recoverable: [],
		openings: fakeHandle<ManagedOpenings>({ underWay: new Map() }),
		navigation: fakeHandle<ManagedNavigation>({}),
		drafts: fakeHandle<ManagedDrafts>({
			value: (_id: string, text: string) => text,
			retireAbsent: () => false,
		}),
		...door,
		...ownerEntry({ current, requestNow: door.requestNow }),
		// The real actions, over the owner entry the pieces below stand in for.
		actions: new ManagedActions(
			actionSession({}, {
				current,
				command: (name: string, args: string[]) => {
					sent.push([name, args]);
					return Promise.resolve(fakeHandle<ManagedOperation>({}));
				},
				completeResult: () => {
					const [name, args] = sent[sent.length - 1];
					if (name === "publishPeeredRoom") {
						current.intent.peering.push({
							id: "publication",
							directory: "foreign",
							name: "annex-here",
							room: "room-access",
							lease: "exact-lease",
						});
					} else {
						assertEquals([name, args], ["revokePeeredRoom", [
							"publication",
							JSON.stringify("exact-lease"),
						]]);
						current.intent.peering = [];
					}
					return Promise.resolve();
				},
			}),
			oneLink({}),
		),
	});
	const files = presentationFiles(page.projection);
	try {
		new ManagedProjection(page, session, files, () => {}, () => {}).apply();
		const operations = managedOperations(page, session);
		await operations.refreshOpsCap("peering");
		assertEquals(page.projection.get().peering?.publications, []);
		const room = store.convByPersistId(page.projection, "source-room");
		assert(room != null, "the source room is shown");
		assertEquals(await operations.publishPeeredRoom(room.key, "annex-here"), "");
		assertEquals(page.projection.get().peering?.publications, [{
			id: "publication",
			name: "annex-here",
			source: "foreign",
			phase: "live",
		}]);
		assertEquals(await operations.revokePeeredPublication("publication"), "");
		assertEquals(page.projection.get().peering?.publications, []);

		// A room the directory can't reach is taken back, and the press says why.
		phase = "publishing";
		unreached = true;
		assertEquals(
			await operations.publishPeeredRoom(room.key, "annex-here"),
			refusalText(new LocalRefusal("publication-unreached", { cause: unreachable })),
		);
		assertEquals(sent.map(([name]) => name).slice(-2), ["publishPeeredRoom", "revokePeeredRoom"]);
		assertEquals(page.projection.get().peering?.publications, []);
	} finally {
		files.close();
	}
});
