// The threads under the page fade away while the page says every connection is lost,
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

/** A page and what reached its mycelium, which ignores a repeated `fade()` and
 * a `regrow()` that follows no `fade()`, as the real one does. */
function watched() {
	const projection = new PageProjection();
	const calls: string[] = [];
	let away = false;
	const set = (next: boolean, call: string) => {
		if (away === next) return;
		away = next;
		calls.push(call);
	};
	const stop = bindGroundToConnections(projection, {
		fade: () => set(true, "fade"),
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

Deno.test("a first dial that fails and then connects neither fades nor regrows", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	patchDir(page.projection, a, { session: "disconnected", overdue: true });
	patchDir(page.projection, a, { session: "connected" });
	assertEquals(page.calls, []);
	page.done();
});

Deno.test("a drop fades the threads once the page says it, and its end regrows them", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	patchDir(page.projection, a, { session: "connected" });
	patchDir(page.projection, a, { session: "reconnecting" });
	patchDir(page.projection, a, { session: "connected" });
	patchDir(page.projection, a, { session: "disconnected" });
	assertEquals(page.calls, [], "a short drop shows nothing");
	patchDir(page.projection, a, { overdue: true });
	assertEquals(page.calls, ["fade"]);
	patchDir(page.projection, a, { session: "connected" });
	assertEquals(page.calls, ["fade", "regrow"]);
	page.done();
});

Deno.test("the threads fade only once every connection is lost", () => {
	const page = watched();
	openDir(page.projection, a, "ocapn://a");
	openDir(page.projection, b, "ocapn://b");
	patchDir(page.projection, a, { session: "connected" });
	patchDir(page.projection, b, { session: "connected" });
	patchDir(page.projection, a, { session: "reconnecting", overdue: true });
	assertEquals(page.calls, []);
	patchDir(page.projection, b, { session: "reconnecting", overdue: true });
	assertEquals(page.calls, ["fade"]);
	forgetDir(page.projection, a);
	assertEquals(page.calls, ["fade"], "letting go of one lost directory brings nothing back");
	patchDir(page.projection, b, { session: "connected" });
	assertEquals(page.calls, ["fade", "regrow"]);
	page.done();
});
