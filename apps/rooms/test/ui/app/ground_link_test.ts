// The threads under the page fade away while the page says every connection is lost,
// and regrow when one comes back. `directory_drops_test.ts` holds when it says so.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { assertEquals } from "../../support/assert.ts";
const { RoomsStore } = await import("../../../web/ui/state/store.ts");
const { forgetDir, openDir, patchDir } = await import("../../../web/ui/state/rooms/dirs.ts");
const { bindGroundToConnections } = await import("../../../web/ui/app/ground_link.ts");
const { dirId } = await import("../../../web/ui/rust/directory_id.ts");
const a = dirId("ocapn://a");
const b = dirId("ocapn://b");

/** A page and what reached its mycelium, which ignores a repeated `fade()` and
 * a `regrow()` that follows no `fade()`, as the real one does. */
function watched() {
	const store = new RoomsStore();
	const calls: string[] = [];
	let away = false;
	const set = (next: boolean, call: string) => {
		if (away === next) return;
		away = next;
		calls.push(call);
	};
	const stop = bindGroundToConnections(store, {
		fade: () => set(true, "fade"),
		regrow: () => set(false, "regrow"),
	});
	return {
		store,
		calls,
		done() {
			stop();
			store.dispose();
		},
	};
}

Deno.test("a first dial that fails and then connects neither fades nor regrows", () => {
	const page = watched();
	openDir(page.store, a, "ocapn://a");
	patchDir(page.store, a, { session: "disconnected", overdue: true });
	patchDir(page.store, a, { session: "connected" });
	assertEquals(page.calls, []);
	page.done();
});

Deno.test("a drop fades the threads once the page says it, and its end regrows them", () => {
	const page = watched();
	openDir(page.store, a, "ocapn://a");
	patchDir(page.store, a, { session: "connected" });
	patchDir(page.store, a, { session: "reconnecting" });
	patchDir(page.store, a, { session: "connected" });
	patchDir(page.store, a, { session: "disconnected" });
	assertEquals(page.calls, [], "a short drop shows nothing");
	patchDir(page.store, a, { overdue: true });
	assertEquals(page.calls, ["fade"]);
	patchDir(page.store, a, { session: "connected" });
	assertEquals(page.calls, ["fade", "regrow"]);
	page.done();
});

Deno.test("the threads fade only once every connection is lost", () => {
	const page = watched();
	openDir(page.store, a, "ocapn://a");
	openDir(page.store, b, "ocapn://b");
	patchDir(page.store, a, { session: "connected" });
	patchDir(page.store, b, { session: "connected" });
	patchDir(page.store, a, { session: "reconnecting", overdue: true });
	assertEquals(page.calls, []);
	patchDir(page.store, b, { session: "reconnecting", overdue: true });
	assertEquals(page.calls, ["fade"]);
	forgetDir(page.store, a);
	assertEquals(page.calls, ["fade"], "letting go of one lost directory brings nothing back");
	patchDir(page.store, b, { session: "connected" });
	assertEquals(page.calls, ["fade", "regrow"]);
	page.done();
});
