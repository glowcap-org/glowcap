// Operator reports keep names scoped and incomplete work visible.
import { describe, groups, parseReport, type Step } from "../../web/ui/ops/deployment.ts";
import { assertEquals } from "../assert.ts";
Deno.test("a room and a member with the same name stay distinct", () => {
	const target = {
		owner: "owner",
		operations: true,
		operate_bots: true,
		bots: ["desk"],
		rooms: [{ name: "desk", policy: "private", members: ["desk"] }],
		rename: [],
		retire: [],
	};
	const report = parseReport({
		revision: "a".repeat(32),
		updated: 1,
		summary: "",
		steps: [],
		accepting: true,
		target,
	});
	if (!report?.target) throw new Error("missing report");
	assertEquals(groups(report.target).flatMap((g) => g.rows.map((r) => r.key)), ["owner", "room/desk", "bot/desk"]);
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
