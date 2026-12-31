// The session's operator state is admitted whole or refused.
import { MAX_OPERATOR_CURSOR } from "../../../lib/generated/application_data.ts";
import { parseOperatorSnapshotJson } from "../../../lib/operator/snapshot.ts";
import { OPERATOR_CATEGORIES } from "../../../lib/operator/vocabulary.ts";
import { assert, assertEquals } from "../../support/assert.ts";

Deno.test("a cursor that is not text a directory writes is refused", () => {
	const each = <T>(value: T) => Object.fromEntries(OPERATOR_CATEGORIES.map((category) => [category, value]));
	const snapshot = (next: unknown) =>
		JSON.stringify({ ...each([]), revision: "1", next: { ...each(null), links: next }, totals: each(0) });
	assertEquals(parseOperatorSnapshotJson(snapshot("4:nameid")).next.links, "4:nameid");
	for (const next of [3, "", "x".repeat(MAX_OPERATOR_CURSOR + 1)]) {
		let refused = false;
		try {
			parseOperatorSnapshotJson(snapshot(next));
		} catch {
			refused = true;
		}
		assert(refused, `a snapshot took ${String(next).slice(0, 8)}`);
	}
});
