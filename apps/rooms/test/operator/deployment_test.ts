// Operator reports keep names scoped and incomplete work visible.
import { advance, fresh, receipt } from "../../web/ui/ops/deployment/interaction.ts";
import { parseReport } from "../../web/ui/ops/deployment/report.ts";
import { branches, resource } from "../../web/ui/ops/deployment/tree.ts";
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
	assertEquals(resource("control/desk/@shared", report.target, report.conditions), "pat operates scout");
	assertEquals(resource("bot/desk", report.target, report.conditions), "scout");
	assertEquals(tree[3].current, 1);
	assertEquals(tree[3].rows.map((r) => r.title), ["pat receives directory diagnostics", "pat operates scout"]);
	for (const key of ["control/desk/@shared", "seat/desk/desk", "session/desk"]) {
		const missing = { ...report.conditions };
		delete missing[key];
		assertEquals(parseReport({ ...report, conditions: missing }), undefined);
	}
	const preparing = branches(report.target, {
		...report.conditions,
		"session/desk": { ...report.conditions["session/desk"], status: "pending" },
		"seat/desk/desk": { ...report.conditions["seat/desk/desk"], needs: ["session/desk"] },
	});
	const rows = preparing.flatMap((group) => group.rows);
	const session = rows.find((row) => row.key === "session/desk");
	assertEquals(session?.title, "Session for scout");
	assertEquals(session?.detail.includes("full permissions"), true);
	assertEquals(session?.detail.includes("Default model local/example"), true);
	assertEquals(rows.find((row) => row.key === "seat/desk/desk")?.needs, ["Session for scout"]);
	assertEquals(bot.title, "scout");
	assertEquals(bot.detail.includes("Default model local/example"), true);
	assertEquals(bot.detail.includes("Default effort high"), true);
	assertEquals(bot.needs, ["#desk"]);
	assertEquals(bot.detail.includes("Private working copy of desk"), true);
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
	assertEquals(tree.map((g) => g.state), ["reconciled", "blocked", "modified", "modified", "modified", "unchecked"]);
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

Deno.test("a broken review cannot silently resume but a submitted repair can still be confirmed", () => {
	const request = "a".repeat(32);
	const node = "owner";
	const report = {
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
	assertEquals(fresh(report, 189_999), true);
	assertEquals(fresh(report, 190_000), false);
	assertEquals(fresh(report, 10_000), false);
	assertEquals(advance(review, report, false), review);
	const expired = advance(review, report, true);
	assertEquals(typeof expired, "string");
	assertEquals(advance(review, { ...report, offers: {} }, false), expired);
	assertEquals(advance(review, { ...report, revision: "b".repeat(32) }, false), expired);
	assertEquals(advance(expired, report, false), expired);
	assertEquals(advance(pending, report, true), pending);
	const verified = { ...report, receipts: [{ ...pending, verified: true }] };
	assertEquals(advance(pending, verified, false), "The host verified the requested changes.");
});
