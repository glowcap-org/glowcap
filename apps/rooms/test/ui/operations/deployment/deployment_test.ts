// Operator reports keep names scoped and incomplete work visible.
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import {
	advance,
	failed,
	fresh,
	nextRead,
	placeOf,
	receipt,
	reviewClosed,
} from "../../../../web/ui/operations/deployment/interaction.ts";
import { parseReport, type Report, REVIEW_FORMAT } from "../../../../web/ui/operations/deployment/report.ts";
import { branches, dependencies, resource, told, work } from "../../../../web/ui/operations/deployment/tree.ts";
import { inventory } from "../../../../web/ui/operations/deployment/inventory.ts";
import { standing } from "../../../../web/ui/operations/deployment/Standing.tsx";
import { opsAddressOf } from "../../../../web/ui/state/operations/address.ts";
import { DEPLOYMENT_PAGE, opsAddress, opsPlaceOf, paneForCap } from "../../../../web/ui/state/operations/panes.ts";
import { holds, leaving, type Seen } from "../../../../web/ui/operations/deployment/Held.tsx";
import { Plan } from "../../../../web/ui/operations/deployment/Plan.tsx";
import { deployment as copy } from "../../../../lib/text/deployment.ts";
import { assert, assertEquals } from "../../../support/assert.ts";
import review from "./sample.json" with { type: "json" };

function fixture() {
	// A copy, so a test that edits its report leaves the next one's alone.
	const report = parseReport({
		...structuredClone(review),
		revision: "a".repeat(32),
		updated: 1,
		summary: "",
	});
	if (!report?.target) throw new Error("missing report");
	return { ...report, target: report.target };
}
Deno.test("the operator accepts only the public review contract", () => {
	const report = fixture();
	assertEquals(report.generation, review.generation);
	for (const format of [undefined, "rooms.plan.v1", "rooms.review.v1", "rooms.review.v3"]) {
		assertEquals(parseReport({ ...report, format }), undefined);
	}
	assertEquals(parseReport({ ...report, admissionDirectories: {} }), undefined);
	assertEquals(parseReport({ ...report, target: null, offers: { owner: true } }), undefined);
	assertEquals(parseReport({ ...report, offers: { "stop/off": true } }), undefined);
});

Deno.test("a room review accounts for every seat selected by the controller", () => {
	const report = structuredClone(fixture());
	const room = report.target.rooms[0];
	room.members = "all";
	assertEquals(parseReport(report), report);
	const unmanaged = structuredClone(report);
	unmanaged.target.rooms[0].manager = "ghost";
	assertEquals(parseReport(unmanaged), undefined);
	const incomplete = structuredClone(report);
	delete incomplete.conditions["seat/desk/desk"];
	assertEquals(parseReport(incomplete), undefined);
	room.members = [{ kind: "bot", project: "desk" }];
	assertEquals(parseReport(report), report);
	room.members.unshift("desk");
	assertEquals(branches(report.target, report.conditions)[1].rows[0].facts?.[copy.namedMembers], "desk");
	room.members.shift();
	const missing = structuredClone(report);
	delete missing.conditions["seat/desk/desk"];
	assertEquals(parseReport(missing), undefined);
	missing.target.rooms[0].members = ["ghost"];
	assertEquals(parseReport(missing), undefined);
	missing.conditions["seat/ghost/desk"] = report.conditions["seat/desk/desk"];
	assertEquals(parseReport(missing), undefined);
	for (const filter of [{ project: "other" }, { project: "desk", harness: "claude" }]) {
		room.members = [{ kind: "bot", ...filter }];
		assertEquals(parseReport(report), undefined);
	}
	room.members = [{ kind: "bot", project: "desk" }];
	for (
		const rule of [{ kind: "session", project: "desk" }, { kind: "bot", project: null }, {
			kind: "bot",
			typo: "desk",
		}]
	) {
		assertEquals(
			parseReport({ ...report, target: { ...report.target, rooms: [{ ...room, members: [rule] }] } }),
			undefined,
		);
	}
	for (const key of ["@shared", "off"]) {
		const extra = structuredClone(report);
		extra.conditions[`seat/${key}/desk`] = report.conditions["seat/desk/desk"];
		assertEquals(parseReport(extra), undefined);
	}
});

Deno.test("an Operations address names a pane, a page under it, or neither", () => {
	const operator = paneForCap("operator");
	assertEquals(opsAddress(operator, DEPLOYMENT_PAGE), "/ops/operator/deployment");
	assertEquals(opsAddressOf("/ops/operator/deployment"), { on: true, segment: "operator", page: "deployment" });
	assertEquals(opsAddressOf("/ops/operator/deployment/"), { on: true, segment: "operator", page: "deployment" });
	assertEquals(opsAddressOf("/ops/operator"), { on: true, segment: "operator", page: null });
	assertEquals(opsAddressOf("/ops/"), { on: true, segment: null, page: null });
	assertEquals(opsAddressOf("/opsroom"), { on: false });
	assertEquals(opsPlaceOf("operator", "deployment"), { pane: operator, page: DEPLOYMENT_PAGE });
	assertEquals(opsPlaceOf("diagnostics", "deployment"), { pane: operator, page: DEPLOYMENT_PAGE });
	assertEquals(opsPlaceOf("operator", "nope"), null);
	assertEquals(opsPlaceOf("irc", "deployment"), null);
	assertEquals(opsPlaceOf("nope", null), null);
});

Deno.test("one tag says how the deployment stands, the most pressing thing first", () => {
	const report = fixture();
	const said = (next: Partial<Report>, lost = "", stale = false) =>
		standing({ report: { ...report, ...next }, lost, stale })?.said;
	const all = (status: string) =>
		Object.fromEntries(
			Object.entries(report.conditions).map(([key, row]) => [key, { ...row, status, messages: [], needs: [] }]),
		) as unknown as Report["conditions"];
	assertEquals(standing({ report: undefined, lost: "", stale: true }), null);
	assertEquals(standing({ report: undefined, lost: "refused", stale: true }), null);
	assertEquals(standing({ report: null, lost: "", stale: true })?.said, copy.noReport);
	assertEquals(said({}), copy.problems(1));
	assertEquals(said({}, "refused", true), copy.notUpdating);
	assertEquals(said({ active: { request: "a", node: "bot/desk" } }), copy.repairing);
	assertEquals(said({ conditions: all("current") }), copy.states.reconciled);
	const changed = all("current");
	changed["bot/desk"] = { ...changed["bot/desk"], status: "pending", messages: ["Restore"], needs: [] };
	assertEquals(said({ conditions: changed }), copy.toReview(1));
	changed["room/desk"] = { ...changed["room/desk"], status: "failed", messages: ["Refused"], needs: [] };
	assertEquals(said({ conditions: changed }), copy.problems(1));
});

Deno.test("the controller's review keeps rooms and bots with the same name distinct", () => {
	const report = fixture();
	assertEquals(parseReport({ ...report, updated: Number.MAX_SAFE_INTEGER }), undefined);
	assertEquals(parseReport({ ...report, conditions: { owner: review.conditions.owner } }), undefined);
	const tree = branches(report.target, report.conditions);
	const bot = tree[2].rows[0];
	assertEquals(resource("control/desk/@shared", report.target, report.conditions), "pat operates scout");
	assertEquals(resource("bot/desk", report.target, report.conditions), "scout");
	assertEquals(tree[3].rows.map((r) => r.title), ["pat receives directory diagnostics", "pat operates scout"]);
	for (const key of ["control/desk/@shared", "seat/desk/desk", "session/desk"]) {
		const missing = { ...report.conditions };
		delete missing[key];
		assertEquals(parseReport({ ...report, conditions: missing }), undefined);
	}
	const blocked = { ...report.conditions["bot/desk"], status: "pending" };
	assertEquals(
		parseReport({
			...report,
			conditions: { ...report.conditions, "bot/desk": blocked },
			offers: { "bot/desk": true },
		}),
		undefined,
	);
	const preparing = branches(report.target, {
		...report.conditions,
		"session/desk": { ...report.conditions["session/desk"], status: "pending" },
		"seat/desk/desk": { ...report.conditions["seat/desk/desk"], needs: ["session/desk"] },
	});
	const rows = preparing.flatMap((group) => group.rows);
	const session = rows.find((row) => row.key === "session/desk");
	assertEquals(session?.title, "Session for scout");
	assertEquals(session?.cells?.Permission, "full");
	assertEquals(session?.facts?.["Default model"], "local/example");
	assertEquals(rows.find((row) => row.key === "seat/desk/desk")?.needs, ["Session for scout"]);
	assertEquals(bot.title, "scout");
	assertEquals(bot.facts?.["Default model"], "local/example");
	assertEquals(bot.facts?.["Default effort"], "high");
	assertEquals(bot.needs, ["#desk"]);
	assertEquals(bot.cells?.["Working copy"], "desk");
	assertEquals(bot.messages, ["#desk: Grant membership"]);
	assertEquals(tree.flatMap((g) => g.rows.map((r) => r.key)), [
		"owner",
		"room/desk",
		"bot/desk",
		"operation/@shared/diagnostics",
		"control/desk/@shared",
		"seat/desk/desk",
		"stop/off",
	]);
	const room = tree[1].rows[0];
	assertEquals(room.state, "unknown");
	assertEquals(room.cells?.Manager, "pat");
	assertEquals(room.facts?.[copy.membershipRule], "Bots marked running in project desk using pi");
	assertEquals(room.detail, copy.membershipScope);
	assertEquals(room.facts?.[copy.members], "scout");
	assertEquals(bot.facts?.Operators, "pat");
	assertEquals(bot.facts?.["Bot key"], "desk");
});
Deno.test("a room or bot stands as the most pressing of its own checks and shows the parts behind it", () => {
	const report = fixture();
	const seen = (conditions: Report["conditions"]) =>
		Object.fromEntries(
			inventory(branches(report.target, conditions)).flatMap((group) =>
				group.subjects.map((one) => [one.row.key, [one.standing.state, ...one.parts.map((part) => part.key)]])
			),
		);
	const settled = Object.fromEntries(
		Object.entries(report.conditions).map((
			[key, row],
		) => [key, { ...row, status: "current" as const, messages: [], needs: [] }]),
	);
	assertEquals(seen(settled), {
		"room/desk": ["reconciled"],
		"bot/desk": ["reconciled"],
		"stop/off": ["unchecked"],
		owner: ["reconciled"],
	});
	const failing = (key: string) => seen({ ...settled, [key]: { ...settled[key], status: "failed" } });
	assertEquals(failing("seat/desk/desk")["room/desk"], ["blocked", "seat/desk/desk"]);
	assertEquals(failing("control/desk/@shared")["bot/desk"], ["blocked", "control/desk/@shared"]);
	assertEquals(failing("operation/@shared/diagnostics").owner, ["blocked", "operation/@shared/diagnostics"]);
	// Its own pending change is not as pressing as a membership that failed.
	assertEquals(
		seen({
			...settled,
			"room/desk": { ...settled["room/desk"], status: "pending" },
			"seat/desk/desk": { ...settled["seat/desk/desk"], status: "failed" },
		})["room/desk"],
		["blocked", "seat/desk/desk"],
	);
	// A repair looks at only its own rows, so nothing is counted as changed.
	const counts = (conditions: Report["conditions"]) =>
		inventory(branches(report.target, conditions)).map((group) => group.asSaved);
	assertEquals(counts(settled), [1, undefined, 1]);
	assertEquals(counts({ ...settled, "room/desk": { ...settled["room/desk"], status: "unchecked" } })[0], undefined);
	// A section where nothing was verified says so once. One with a verified row
	// marks the rest, because a row without a mark reads as saved.
	const said = (conditions: Report["conditions"]) => {
		const [rooms, bots] = inventory(branches(report.target, conditions));
		return [rooms, bots].map(({ unchecked, quiet }) => [unchecked, quiet]);
	};
	assertEquals(said(settled), [[0, false], [1, false]]);
	assertEquals(said({ ...settled, "bot/desk": { ...settled["bot/desk"], status: "working" } })[1], [1, true]);
	// A link for a session with no row of its own is still shown.
	const stray = { ...settled["operation/@shared/diagnostics"], status: "failed" as const };
	assertEquals(seen({ ...settled, "operation/gone/trace": stray }).owner, ["blocked", "operation/gone/trace"]);
});
Deno.test("a bot's repair tells each step once, and a withdrawal is no trouble", () => {
	const report = fixture();
	const row = report.conditions["bot/desk"];
	const change = { status: "pending" as const, messages: ["Install"] };
	const pending = { ...row, ...change, needs: [] };
	const keys = (conditions: Report["conditions"], approved: string) =>
		told(work(branches(report.target, conditions)).changes.flatMap((group) => group.changes), approved)
			.map(({ key }) => key);
	const settled = Object.fromEntries(
		Object.entries(report.conditions).map((
			[key, one],
		) => [key, { ...one, status: "current" as const, messages: [], needs: [] }]),
	);
	const parts = {
		...settled,
		"session/desk": pending,
		"seat/desk/desk": { ...settled["seat/desk/desk"], ...change },
	};
	const all = { ...parts, "bot/desk": pending };
	assertEquals(keys(all, "bot/desk"), ["bot/desk"]);
	assertEquals(keys(all, "bots"), ["bot/desk"]);
	// The bot's row repeats the seat's step, but the approval is for the seat.
	const seat = { ...settled, "seat/desk/desk": parts["seat/desk/desk"], "bot/desk": pending };
	assertEquals(keys(seat, "seat/desk/desk"), ["seat/desk/desk"]);
	assertEquals(keys(seat, "memberships"), ["seat/desk/desk"]);
	const reason = "Approval withdrawn";
	const stopped = {
		...report,
		conditions: { ...settled, deployment: { ...pending, status: "failed" as const, messages: [reason] } },
	};
	const ack = { request: "a", node: "bot/desk", verified: false, reason };
	const said = (withdrawn: boolean) =>
		standing({ report: { ...stopped, receipts: [{ ...ack, withdrawn }] }, lost: "", stale: false })
			?.said;
	assertEquals(said(false), copy.problems(1));
	assertEquals(said(true) === copy.problems(1), false);
});
Deno.test("impact follows transitive dependencies once even with overlapping paths and cycles", () => {
	const report = fixture();
	const tree = branches(report.target, report.conditions);
	const room = tree[1].rows[0];
	const bot = tree[2].rows[0];
	const impacted = dependencies(tree, report.conditions);
	assertEquals(impacted(room).map((row) => row.key), ["bot/desk", "seat/desk/desk", "control/desk/@shared"]);
	assertEquals(impacted(bot).map((row) => row.key), ["control/desk/@shared"]);
	const overlapping = structuredClone(report.conditions);
	overlapping["control/desk/@shared"].needs.push("room/desk");
	overlapping["room/desk"].needs.push("control/desk/@shared");
	assertEquals(dependencies(tree, overlapping)(room).length, 3);
});
Deno.test("only an exact verified receipt confirms a request", () => {
	const pending = { request: "a".repeat(32), node: "room/desk" };
	const verified = { node: pending.node, said: "The host verified the requested changes.", kind: "success" as const };
	const report: Report = {
		format: REVIEW_FORMAT,
		revision: "b".repeat(32),
		summary: "",
		updated: 1,
		target: null,
		active: null,
		conditions: {},
		offers: {},
	};
	const ack = { request: pending.request, node: pending.node, verified: true };
	assertEquals(
		receipt(pending, { ...report, active: pending, receipts: [{ ...ack, request: "c".repeat(32) }, ack] }),
		verified,
	);
	assertEquals(parseReport({ ...report, receipts: [{ ...ack, verified: "yes" }] }), undefined);
	const withdrawal = { ...pending, withdrawing: true };
	assertEquals(receipt(withdrawal, { ...report, active: pending }), undefined);
	assertEquals(
		receipt(withdrawal, {
			...report,
			receipts: [{ ...ack, verified: false, withdrawn: true, reason: "Approval withdrawn" }],
		}),
		{ node: pending.node, said: "Approval withdrawn" },
	);
	// A step that failed before the withdrawal was read is still a failure.
	const ended = { ...ack, verified: false, withdrawn: false, reason: "Container failed to start" };
	assertEquals(receipt(withdrawal, { ...report, receipts: [ended] }), {
		node: pending.node,
		said: ended.reason,
		kind: "failure",
	});
	assertEquals(parseReport({ ...report, receipts: [{ ...ack, withdrawn: "yes" }] }), undefined);
	const finished = { ...report, receipts: [ack] };
	const tooLate = {
		node: pending.node,
		said: "The host finished and verified the repair before it could be withdrawn.",
	};
	assertEquals(receipt(withdrawal, finished), tooLate);
	assertEquals(
		advance(failed(withdrawal, withdrawal, { why: "No reply", unanswered: true }), finished, false),
		tooLate,
	);
	// A refused withdrawal leaves the approval, whose end is still said.
	const kept = failed(withdrawal, withdrawal, { why: "Too late", unanswered: false });
	assertEquals(kept, { ...pending, notice: "Too late" });
	assertEquals(advance(kept, finished, false), receipt(pending, finished));
	assertEquals(receipt(pending, { ...report, active: pending }), undefined);
	const other = { ...pending, node: "bot/desk" };
	assertEquals(receipt(pending, { ...report, active: other }), receipt(pending, report));
	assertEquals(parseReport({ ...report, active: other, offers: { "bot/desk": true } }), undefined);
	assertEquals(parseReport({ ...report, active: other })?.active, other);
	assertEquals(receipt(pending, { ...report, receipts: [ack] }), verified);
	assertEquals(
		receipt(pending, { ...report, receipts: [{ ...ack, verified: false, reason: "Room changed" }] }),
		{ node: pending.node, said: "Room changed", kind: "failure" as const },
	);
	assertEquals(
		receipt(pending, { ...report, receipts: [{ ...ack, node: "bot/desk" }] })?.said.includes("did not confirm"),
		true,
	);
	assertEquals(parseReport({ ...report, conditions: { owner: { status: "invalid", messages: [] } } }), undefined);
});

Deno.test("an answer is said beside the change it is about, and in the head once that is another's", () => {
	const node = "bot/desk";
	const groups = [
		{ key: "bots", changes: [{ key: node }, { key: "bot/two" }] },
		{ key: "rooms", changes: [{ key: "room/desk" }] },
	];
	const sent = { request: "a", node };
	const refused = { node, said: "Not now", kind: "failure" as const };
	assertEquals(placeOf(sent, null, groups), node);
	assertEquals(placeOf(refused, null, groups), node);
	assertEquals(placeOf({ ...sent, node: "bots" }, null, groups), "bots");
	// A group of one has no review of its own, and a change can leave the list.
	assertEquals(placeOf({ ...sent, node: "rooms" }, null, groups), "");
	assertEquals(placeOf({ ...refused, node: "bot/gone" }, null, groups), "");
	assertEquals(placeOf({ node, said: "Verified", kind: "success" }, null, groups), "");
	// A refused withdrawal still waits on the repair. An older refusal does not.
	assertEquals(placeOf({ ...sent, notice: "Too late" }, sent, []), node);
	assertEquals(placeOf(refused, { request: "b", node }, []), "");
	assertEquals(placeOf(reviewClosed(node, false), { request: "b", node }, []), "");
	assertEquals(placeOf(sent, { request: "b", node: "bot/two" }, []), "");
	assertEquals([placeOf(null, null, groups), placeOf({ review: sent }, null, groups)], ["", ""]);
});

Deno.test("a broken review cannot silently resume but a submitted repair can still be confirmed", () => {
	const request = "a".repeat(32);
	const node = "owner";
	const report: Report = {
		format: REVIEW_FORMAT,
		revision: request,
		summary: "",
		updated: 100_000,
		target: null,
		active: null,
		conditions: {},
		offers: { [node]: true as const },
	};
	const pending = { request, node };
	const review = { review: pending };
	// A controller waits a minute between reports and then surveys the host. A
	// page that reads now and then still sees each before the last goes stale.
	for (const survey of [0, 2_000, 10_000, 20_000]) {
		const cycle = 60_000 + survey;
		for (let begun = 0; begun < cycle; begun += 700) {
			let now = begun;
			while (now < begun + 20 * cycle) {
				const held = { ...report, updated: Math.floor(now / cycle) * cycle };
				const wait = nextRead(30_000, held, now) + 400;
				assertEquals(fresh(held, now + wait), true, `a ${survey} ms survey read at ${now}`);
				now += wait;
			}
		}
	}
	assertEquals(nextRead(30_000, report, 190_000), 30_000);
	assertEquals(nextRead(3_000, report, 100_000), 3_000);
	assertEquals(fresh(report, 189_999), true);
	assertEquals(fresh(report, 190_000), false);
	assertEquals(fresh(report, 10_000), false);
	assertEquals(advance(review, report, false), review);
	const expired = reviewClosed(node, false);
	// A report that stopped is not a newer check, and the review says which.
	assertEquals(advance(review, report, true), reviewClosed(node, true));
	assertEquals(reviewClosed(node, true).said === expired.said, false);
	assertEquals(advance(review, { ...report, offers: {} }, false), expired);
	assertEquals(advance(review, { ...report, revision: "b".repeat(32) }, false), expired);
	assertEquals(advance(expired, report, false), expired);
	assertEquals(advance(pending, report, true), pending);
	const verified = { ...report, receipts: [{ ...pending, verified: true }] };
	const uncertain = failed(pending, pending, { why: "Connection lost", unanswered: true });
	assertEquals(advance(uncertain, report, true), uncertain);
	// Once the host lists the approval as active, it was heard after all. A
	// refused withdrawal still says so beside it.
	const active = { ...report, active: pending };
	assertEquals(advance(uncertain, active, false), pending);
	assertEquals(advance(uncertain, active, true), uncertain);
	const withdrawal = { ...pending, withdrawing: true };
	for (const unanswered of [true, false]) {
		const said = failed(withdrawal, withdrawal, { why: "Too late", unanswered });
		assertEquals(advance(said, active, false), said);
	}
	const done = advance(uncertain, verified, false);
	assertEquals(done, { node, said: "The host verified the requested changes.", kind: "success" });
	for (const unanswered of [true, false]) {
		assertEquals(failed(done, pending, { why: "Late failure", unanswered }), done);
	}
	const refused = failed(pending, pending, { why: "Not now", unanswered: false });
	assertEquals(refused, { node, said: "Not now", kind: "failure" });
	assertEquals(advance(refused, report, false), refused, "a refused request waits for nothing");
	assertEquals(advance(pending, verified, false), done);
});

Deno.test("a removal needs a host check and never becomes an operator repair", () => {
	const report = fixture();
	report.target.bots.old = { state: "removed" };
	const key = "remove/old";
	const removed = () => branches(report.target, report.conditions).find((g) => g.key === "removed");
	assertEquals(parseReport(report)?.target, report.target);
	assertEquals(removed()?.rows[0].state, "unchecked");
	report.conditions[key] = { ...report.conditions.owner, status: "failed", messages: ["Run configure --remove old"] };
	assertEquals(removed()?.rows[0].messages, ["Run configure --remove old"]);
	assertEquals(removed()?.rows[0].state, "blocked");
	report.conditions[key] = { ...report.conditions.owner, status: "current" };
	assertEquals(removed()?.rows[0].state, "reconciled");
	assertEquals(removed()?.rows[0].label, "Absent");
	const bots = () => inventory(branches(report.target, report.conditions))[1];
	const settle = () => {
		report.conditions["stop/off"] ??= { ...report.conditions.owner };
		for (const row of Object.values(report.conditions)) {
			Object.assign(row, { status: "current", messages: [], needs: [] });
		}
	};
	settle();
	assertEquals([bots().asSaved, bots().subjects.length], [3, 3]);
	// Gone, but the host still holds its record.
	report.conditions[key].managed = true;
	assertEquals(removed()?.rows[0].label, copy.states.removal);
	assertEquals([bots().asSaved, bots().subjects[0].row.key], [2, key]);
	assertEquals(standing({ report, lost: "", stale: false })?.said, copy.states.removal);
	report.conditions[key] = { ...report.conditions[key], status: "pending", managed: false };
	assertEquals(removed()?.rows[0].label, copy.states.removal);
	assertEquals(removed()?.changes, []);
	delete report.target.bots.old;
	report.conditions[key].managed = true;
	assertEquals(removed()?.rows[0].detail, copy.omitted);
	assertEquals(removed()?.changes, []);
	assertEquals(parseReport({ ...report, offers: { [key]: true } }), undefined);
});

Deno.test("each glowcap call the page gives the host is one the configuration guide gives", () => {
	const file = new URL("../../../../web/deploy/configure.md", import.meta.url);
	const guide = Deno.readTextFileSync(file);
	// The page's link opens the file these commands are checked against.
	assert(
		file.pathname.endsWith(new URL(copy.changeGuide.href).pathname.split("/blob/main")[1]),
		"the page links to another file than the guide",
	);
	// Whole lines of the guide's code blocks and whole spans of its prose, so a
	// command that lost a flag matches nothing.
	const given = new Set([...guide.split("\n"), ...guide.matchAll(/`([^`\n]+)`/g).map(([, span]) => span)]);
	const calls = copy.changeSteps.flatMap(({ command }) => command.match(/glowcap [^|)]*[^|) ]/g) ?? []);
	assertEquals(calls.length, copy.changeSteps.length);
	for (const call of calls) assert(given.has(call), `the guide has no ${call}`);
});

Deno.test("a reader who cannot act on what needs attention is told who can", () => {
	const report = fixture();
	// Every check settled but the one in trouble, so the hint answers to it alone.
	const failing = (key: string, message: string): Report["conditions"] => ({
		...Object.fromEntries(
			Object.entries(report.conditions).map((
				[at, row],
			) => [at, { ...row, status: "current" as const, messages: [], needs: [] }]),
		),
		[key]: { ...report.conditions.owner, status: "failed", messages: [message], needs: [] },
	});
	const conditions = failing("room/desk", "Room is gone");
	const page = (acts: boolean, failed: Report["conditions"] = conditions) =>
		renderToStaticMarkup(createElement(Plan, {
			groups: branches(report.target, failed),
			conditions: failed,
			repair: () => null,
			reviewing: undefined,
			approved: false,
			acts,
			answer: () => null,
		}));
	assert(page(false).includes("Room is gone"), "the failed room is not drawn");
	assert(page(false).includes(copy.lookOnlyProblems), "a diagnostics reader is not told who can act");
	assert(!page(true).includes(copy.lookOnlyProblems), "an operator is told to find an operator");
	const stop = failing("stop/off", "Stop failed");
	assert(page(false, stop).includes("Stop failed"), "the failed stop is not drawn");
	assert(!page(false, stop).includes(copy.lookOnlyProblems), "an operator is named for the host's own work");
});

Deno.test("the change steps stay put only for a reader who is at them", () => {
	const command = {};
	const top: Seen = { here: false, fits: false, focus: null, focusShown: false };
	// The report's sections are gone, so the page no longer scrolls.
	const short = { fits: true };
	const through = (before: Seen, gone: Partial<Seen>, back: Partial<Seen>) => {
		const left = leaving(before);
		return [
			holds(before, left),
			holds({ ...before, ...short, ...gone }, left),
			holds({ ...before, ...back }, left),
		];
	};
	const steps = { ...top, here: true };
	// Scrolled to the steps. The short page stands at its top while the report is away.
	assertEquals(through(steps, { here: false }, {}), [true, true, true]);
	assertEquals(
		through({ ...steps, focus: command, focusShown: true }, { here: false }, {}),
		[true, true, true],
	);
	// Waiting at the top for the report.
	assertEquals(through(top, {}, {}), [false, false, false]);
	// At the top, with focus still on a command copied earlier. The short page shows it again.
	const copied = { ...top, focus: command };
	assertEquals(through(copied, { focusShown: true }, {}), [false, false, false]);
	// Then the reader goes back to another command, and is held.
	assertEquals(holds({ ...copied, ...short, focus: {}, focusShown: true }, leaving(copied)), true);
});
