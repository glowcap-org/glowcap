// The Timeline gutter uses the same row ordering as the engine lists.
import { assertEquals } from "@std/assert";
import { applyRowOrder } from "./event-helpers.ts";

Deno.test("row ordering uses the current rows and keeps unlisted insertion order", () => {
	const rows = Object.freeze(["a", "b", "c", "d"]);
	assertEquals(applyRowOrder(rows, undefined), rows);
	assertEquals(applyRowOrder(rows, []), rows);
	assertEquals(applyRowOrder(rows, ["ghost", "c", "a", "c", "another-ghost"]), ["c", "a", "b", "d"]);
});
