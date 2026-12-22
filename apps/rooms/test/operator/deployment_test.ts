// Operator reports keep names scoped and incomplete work visible.
import { branches, type Condition, describe, groups, parseReport, receipt } from "../../web/ui/ops/deployment.ts";
import { assertEquals } from "../assert.ts";
Deno.test("a room and a member with the same name stay distinct", () => {
	const target = {
		owner: "owner",
		operations: true,
		operate_bots: true,
		bots: {
			off: { state: "stopped" as const },
			desk: { nickname: "scout", state: "running" as const, harness: "pi", permission: "full", project: "desk" },
		},
		rooms: [{ name: "desk", policy: "private", members: "all" }],
	};
	const dependencies = { owner: [], "room/desk": ["owner"], "bot/desk": ["owner", "room/desk"] };
	const report = parseReport({
		dependencies,
		generation: "b".repeat(64),
		revision: "a".repeat(32),
		updated: 1,
		summary: "",
		conditions: {},
		offers: {},
		active: null,
		target,
	});
	if (!report?.target) throw new Error("missing report");
	assertEquals(parseReport({ ...report, dependencies: { owner: [] } }), undefined);
	const bot = groups(report.target, dependencies).flatMap((g) => g.rows).find((row) => row.key === "bot/desk");
	assertEquals(bot?.title, "scout");
	assertEquals(bot?.requires, ["owner", "room/desk"]);
	assertEquals(bot?.detail.includes("Private working copy of desk"), true);
	assertEquals(groups(report.target, dependencies).flatMap((g) => g.rows.map((r) => r.key)), [
		"owner",
		"room/desk",
		"bot/desk",
		"stop/off",
	]);
});
Deno.test("an unchecked or uncertain resource cannot appear current", () => {
	assertEquals(describe([]).state, "Unchecked");
	assertEquals(
		describe([{ status: "current", messages: [] }, { status: "unknown", messages: ["No reply"] }]).state,
		"Blocked",
	);
});
Deno.test("only an exact verified receipt confirms a request", () => {
	const pending = { request: "a".repeat(32), node: "room/desk" };
	const report = {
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
		"The host verified the requested changes.",
	);
	assertEquals(parseReport({ ...report, receipts: [{ ...ack, verified: "yes" }] }), undefined);
	const withdrawal = { ...pending, withdrawing: true };
	assertEquals(receipt(withdrawal, { ...report, active: pending }), undefined);
	assertEquals(
		receipt(withdrawal, { ...report, receipts: [{ ...ack, verified: false, reason: "Approval withdrawn" }] }),
		"Approval withdrawn",
	);
	assertEquals(receipt(withdrawal, { ...report, receipts: [ack] }), "The host verified the requested changes.");
	assertEquals(receipt(pending, { ...report, active: pending }), undefined);
	const other = { ...pending, node: "bot/desk" };
	assertEquals(receipt(pending, { ...report, active: other }), receipt(pending, report));
	assertEquals(parseReport({ ...report, active: other, offers: { "bot/desk": true } }), undefined);
	assertEquals(parseReport({ ...report, active: other })?.active, other);
	assertEquals(receipt(pending, { ...report, receipts: [ack] }), "The host verified the requested changes.");
	assertEquals(
		receipt(pending, { ...report, receipts: [{ ...ack, verified: false, reason: "Room changed" }] }),
		"Room changed",
	);
	assertEquals(
		receipt(pending, { ...report, receipts: [{ ...ack, node: "bot/desk" }] })?.includes("did not confirm"),
		true,
	);
	assertEquals(parseReport({ ...report, conditions: { owner: { status: "invalid", messages: [] } } }), undefined);
});
Deno.test("branch review lists only its own changes and requires complete checks", () => {
	const cfg = {
		owner: "pat",
		operations: true,
		operate_bots: false,
		bots: { one: { state: "running" as const, harness: "claude", permission: "safe", project: null } },
		rooms: ["one", "two"].map((name) => ({ name, policy: "private", members: [] })),
	};
	const conditions: Record<string, Condition> = {
		owner: { status: "current", messages: [] },
		"room/one": { status: "pending", messages: ["one"] },
		"room/two": { status: "pending", messages: ["two"] },
		"bot/one": { status: "current", messages: [] },
		"session/one": { status: "current", messages: [] },
		"seat/one/one": { status: "pending", messages: ["Grant membership"] },
	};
	const tree = () =>
		branches(cfg, conditions, {
			owner: [],
			"room/one": ["owner"],
			"room/two": ["owner"],
			"bot/one": ["owner", "room/one"],
		});
	const rooms = () => tree()[1];
	assertEquals(rooms().repair, true);
	assertEquals(rooms().changes.flatMap((r) => r.messages), ["one", "two"]);
	assertEquals(tree()[2].rows[0].messages, ["#one: Grant membership"]);
	const bot = () => tree()[2].rows[0];
	assertEquals(bot().state, "Modified");
	delete conditions["seat/one/one"];
	assertEquals(bot().state, "Unchecked");
	conditions["seat/one/one"] = { status: "current", messages: [] };
	assertEquals(bot().state, "Reconciled");
	delete conditions["session/one"];
	assertEquals(bot().state, "Unchecked");
	conditions.owner.status = "pending";
	assertEquals(rooms().repair, false);
	assertEquals(rooms().rows[0].needs, ["pat"]);
	conditions["room/two"].status = "failed";
	assertEquals(rooms().state, "Blocked");
	delete conditions["room/two"];
	assertEquals(rooms().state, "Unchecked");
});
