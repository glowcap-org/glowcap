// Operator reports keep names scoped and incomplete work visible.
import { branches, parseReport, receipt } from "../../web/ui/ops/deployment.ts";
import { assertEquals } from "../assert.ts";
import review from "./deployment.json" with { type: "json" };

Deno.test("the controller's review keeps rooms and bots with the same name distinct", () => {
	const report = parseReport({
		...review,
		generation: "b".repeat(64),
		revision: "a".repeat(32),
		updated: 1,
		summary: "",
	});
	if (!report?.target) throw new Error("missing report");
	assertEquals(parseReport({ ...report, conditions: { owner: review.conditions.owner } }), undefined);
	const tree = branches(report.target, report.conditions);
	const bot = tree[2].rows[0];
	assertEquals(bot.title, "scout");
	assertEquals(bot.needs, ["#desk"]);
	assertEquals(bot.detail.includes("Private working copy of desk"), true);
	assertEquals(bot.messages, ["#desk: Grant membership"]);
	assertEquals(tree.flatMap((g) => g.rows.map((r) => r.key)), ["owner", "room/desk", "bot/desk", "stop/off"]);
	assertEquals(tree.map((g) => g.state), ["Reconciled", "Blocked", "Modified", "Unchecked"]);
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
