// The threads under the page dim while the page says every connection is lost,
// and regrow when one comes back. `directory_drops_test.ts` holds when it says so.
/// <reference lib="dom" />
import "./support/match_media.ts";
import { assertEquals } from "./assert.ts";
const { PageProjection } = await import("../web/ui/store/projection.ts");
const { forgetDir, openDir, patchDir } = await import("../web/ui/store/dirs.ts");
const { bindGroundToConnections } = await import("../web/ui/mycelium/link.ts");
const { dirId } = await import("../web/ui/rooms/directory.ts");
const a = dirId("ocapn://a");
const b = dirId("ocapn://b");

/** A page and what reached its mycelium, which ignores a repeated `dim()` and
 * a `regrow()` that follows no `dim()`, as the real one does. */
function watched() {
	const projection = new PageProjection();
	const calls: string[] = [];
	let dimmed = false;
	const set = (next: boolean, call: string) => {
		if (dimmed === next) return;
		dimmed = next;
		calls.push(call);
	};
	const stop = bindGroundToConnections(projection, {
		dim: () => set(true, "dim"),
		regrow: () => set(false, "regrow"),
	});
	return {
		projection,
		calls,
		done() {
			stop();
			projection.dispose();
		},
	};
}

Deno.test("a first dial that fails and then connects neither dims nor regrows", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	patchDir(page.projection, a, { session: "disconnected", overdue: true });
	patchDir(page.projection, a, { session: "connected" });
	assertEquals(page.calls, []);
	page.done();
});

Deno.test("a drop dims the threads once the page says it, and its end regrows them", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	patchDir(page.projection, a, { session: "connected" });
	patchDir(page.projection, a, { session: "reconnecting" });
	patchDir(page.projection, a, { session: "connected" });
	patchDir(page.projection, a, { session: "disconnected" });
	assertEquals(page.calls, [], "a short drop shows nothing");
	patchDir(page.projection, a, { overdue: true });
	assertEquals(page.calls, ["dim"]);
	patchDir(page.projection, a, { session: "connected" });
	assertEquals(page.calls, ["dim", "regrow"]);
	page.done();
});

Deno.test("the threads dim only once every connection is lost", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	openDir(page.projection, b, "ocapn://b");
	patchDir(page.projection, a, { session: "connected" });
	patchDir(page.projection, b, { session: "connected" });
	patchDir(page.projection, a, { session: "reconnecting", overdue: true });
	assertEquals(page.calls, []);
	patchDir(page.projection, b, { session: "reconnecting", overdue: true });
	assertEquals(page.calls, ["dim"]);
	forgetDir(page.projection, a);
	assertEquals(page.calls, ["dim"], "letting go of one lost directory brings nothing back");
	patchDir(page.projection, b, { session: "connected" });
	assertEquals(page.calls, ["dim", "regrow"]);
	page.done();
});
