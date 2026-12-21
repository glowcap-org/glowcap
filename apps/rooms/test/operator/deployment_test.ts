// Operator reports keep names scoped and incomplete work visible.
import {
	branches,
	describe,
	groups,
	parseReport,
	receipt,
	remaining,
	resource,
	type Step,
} from "../../web/ui/ops/deployment.ts";
import { assertEquals } from "../assert.ts";
Deno.test("a room and a member with the same name stay distinct", () => {
	const target = {
		owner: "owner",
		operations: true,
		operate_bots: true,
		bots: { desk: { harness: "pi", permission: "full", project: "desk" } },
		rooms: [{ name: "desk", policy: "private", members: "all" }],
		rename: [],
		retire: [],
	};
	const dependencies = { owner: [], "room/desk": ["owner"], "bot/desk": ["owner", "room/desk"] };
	const report = parseReport({
		dependencies,
		generation: "b".repeat(64),
		revision: "a".repeat(32),
		updated: 1,
		summary: "",
		steps: [],
		accepting: true,
		target,
	});
	if (!report?.target) throw new Error("missing report");
	assertEquals(parseReport({ ...report, dependencies: { owner: [] } }), undefined);
	const bot = groups(report.target, dependencies).flatMap((g) => g.rows).find((row) => row.key === "bot/desk");
	assertEquals(bot?.requires, ["owner", "room/desk"]);
	assertEquals(bot?.detail.includes("Private working copy of desk"), true);
	assertEquals(groups(report.target, dependencies).flatMap((g) => g.rows.map((r) => r.key)), [
		"owner",
		"room/desk",
		"bot/desk",
	]);
});
Deno.test("an unchecked dependency is never shown as reconciled", () => {
	const steps: Step[] = [];
	assertEquals(describe(steps).state, "Unchecked");
	for (
		const [phase, status, state] of [["plan", "planned", "Modified"], ["apply", "reconciling", "Reconciling"], [
			"apply",
			"unconfirmed",
			"Blocked",
		], ["verify", "skipped", "Blocked"]] as const
	) {
		steps.push({ target: "owner", phase, status, message: "" });
		assertEquals(describe(steps).state, state);
	}
});
Deno.test("only a completed report with a matching receipt confirms a repair", () => {
	const pending = { revision: "a".repeat(32), node: "rooms" };
	const execution = {
		id: pending.revision,
		request: pending.revision,
		node: "rooms",
		state: "verified" as const,
		updated: 1,
		pending: null,
		completed: ["room/one"],
	};
	const report = {
		execution,
		revision: "b".repeat(32),
		target: null,
		updated: 2,
		summary: "",
		steps: [],
		accepting: true,
	};
	assertEquals(
		receipt(pending, { ...report, accepting: false, execution: { ...execution, state: "running" } }),
		undefined,
	);
	assertEquals(receipt(pending, report), "");
	assertEquals(parseReport({ ...report, resume: [5] }), undefined);
	const steps = ["room/desk", "bot/desk", "room/other", "owner"].map((target) => ({
		target,
		status: "planned",
		phase: "plan",
		message: "restore",
	}));
	assertEquals(remaining({ ...report, steps, resume: [0, 2] }).map((s) => resource(s.target)), ["#desk", "#other"]);
	assertEquals(
		remaining({ ...report, steps, resume: [1], execution: { ...execution, node: "bot/desk" } }).map((s) =>
			s.target
		),
		[
			"bot/desk",
		],
	);
	assertEquals(parseReport({ ...report, execution: { ...execution, state: "bad" } }), undefined);
	assertEquals(
		receipt({ ...pending, action: "pause" }, { ...report, execution: { ...execution, state: "paused" } }),
		"",
	);
	assertEquals(receipt({ ...pending, action: "cancel" }, report)?.includes("did not confirm"), true);
	assertEquals(
		receipt(pending, { ...report, execution: { ...execution, request: "c".repeat(32) } })?.includes(
			"did not confirm",
		),
		true,
	);
});
Deno.test("branch review lists only its own changes and requires complete checks", () => {
	const cfg = {
		owner: "pat",
		operations: true,
		operate_bots: false,
		bots: { one: { harness: "claude", permission: "safe", project: null } },
		rooms: ["one", "two"].map((name) => ({ name, policy: "private", members: [] })),
		rename: [],
		retire: [],
	};
	const steps = ["bot/one", "room/one", "room/two"].map((target) => ({
		target,
		phase: "plan",
		status: "planned",
		message: "change",
	}));
	steps.push({ target: "owner", phase: "plan", status: "current", message: "" });
	const rooms = () =>
		branches(cfg, steps, { owner: [], "room/one": ["owner"], "room/two": ["owner"], "bot/one": ["owner"] })[1];
	assertEquals(rooms().repair, true);
	assertEquals(rooms().changes.flatMap((r) => r.messages), steps.slice(1, 3));
	steps[3].status = "planned";
	assertEquals(rooms().repair, false);
	assertEquals(rooms().rows[0].needs, ["pat"]);
	steps[2].status = "blocked";
	assertEquals(rooms().state, "Blocked");
	steps[1].status = "current";
	steps.splice(2, 1);
	assertEquals(rooms().state, "Unchecked");
	assertEquals(rooms().repair, false);
});
