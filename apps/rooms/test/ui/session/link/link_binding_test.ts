// The page's foreground and network facts reach its link to the session: the
// browser's events reach the page, a return or a regained network wakes the
// link once, and a hidden or offline page waits.
import "../../../support/match_media.ts";
import { assertEquals } from "../../../support/assert.ts";
import { closed, FakeClock } from "../../../support/attached_link.ts";
import { settle } from "../../../support/wait.ts";
import { AttachedLink } from "../../../../web/ui/session/link/link.ts";

const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");
const { bindLinkToPage } = await import("../../../../web/ui/session/link/link_binding.ts");
const { bindNetwork, bindTabVisibility, endWithPage } = await import("../../../../web/ui/app/start/watch_tab.ts");

function bound() {
	const tab = new RoomsTab();
	const clock = new FakeClock();
	let dials = 0;
	let probes = 0;
	let outcome: () => Promise<void> = () => Promise.reject(closed());
	const link = new AttachedLink({
		dial: (live) => {
			dials++;
			return outcome().then(live);
		},
		probe: () => {
			probes++;
			return Promise.resolve();
		},
		changed: () => {},
	}, clock);
	const stop = bindLinkToPage(tab.store, link);
	return {
		tab,
		link,
		clock,
		stop,
		counts: () => [dials, probes],
		reachable: () => outcome = () => Promise.resolve(),
	};
}

Deno.test("a return to a live link probes it once, and a return to a lost one dials now", async () => {
	const { tab, link, counts, stop } = bound();
	tab.store.noteVisibility(false);
	tab.store.noteVisibility(true);
	await settle();
	assertEquals(counts(), [0, 1]);
	link.lost(closed(), link);
	await settle();
	assertEquals([link.state.kind, counts()], ["waiting", [1, 1]]);
	tab.store.noteVisibility(false);
	tab.store.noteVisibility(true);
	assertEquals(counts()[0], 2, "one return is one dial");
	stop();
});

Deno.test("a device that loses its network waits for it, and dials as soon as it is back", async () => {
	const { tab, link, clock, counts, reachable, stop } = bound();
	link.lost(closed(), link);
	await settle();
	tab.store.noteOnline(false);
	clock.advance(60_000);
	assertEquals([link.state.kind, counts()[0]], ["waiting", 1], "no dial while the device has no network");
	reachable();
	tab.store.noteOnline(true);
	await settle();
	assertEquals([link.live, counts()[0]], [true, 2]);
	stop();
});

/** Run `body` with a document whose hidden flag the test sets, and with the
 * device reporting `online`. Deno has neither, so both are put in place and
 * taken away again. */
function inBrowser(online: boolean, body: (document: EventTarget & { hidden: boolean }) => void) {
	const document = Object.assign(new EventTarget(), { hidden: false });
	Object.defineProperty(globalThis, "document", { value: document, configurable: true });
	Object.defineProperty(navigator, "onLine", { value: online, configurable: true });
	try {
		body(document);
	} finally {
		Reflect.deleteProperty(globalThis, "document");
		Reflect.deleteProperty(navigator, "onLine");
	}
}

Deno.test("the page's visibility counts a return, and a stopped binding hears nothing", () => {
	inBrowser(true, (document) => {
		const tab = new RoomsTab();
		const stop = bindTabVisibility(tab.store);
		const show = (visible: boolean) => {
			document.hidden = !visible;
			document.dispatchEvent(new Event("visibilitychange"));
			return [tab.store.get().visible, tab.store.get().returns];
		};
		const before = tab.store.get().returns;
		assertEquals(show(false), [false, before]);
		assertEquals(show(true), [true, before + 1]);
		stop();
		assertEquals(show(false), [true, before + 1]);
		tab.store.dispose();
	});
});

Deno.test("a page left ends its session once, and loads afresh when Back shows it again", () => {
	const seen: string[] = [];
	endWithPage(() => seen.push("end"), () => seen.push("reload"));
	dispatchEvent(Object.assign(new Event("pageshow"), { persisted: false }));
	assertEquals(seen, [], "a first show changes nothing");
	dispatchEvent(new Event("pagehide"));
	dispatchEvent(Object.assign(new Event("pageshow"), { persisted: true }));
	assertEquals(seen, ["end", "reload"]);
	dispatchEvent(new Event("pagehide"));
	assertEquals(seen, ["end", "reload"], "the session ends once");
});

Deno.test("the device's network reports reach the page, starting from what it says now", () => {
	inBrowser(false, () => {
		const tab = new RoomsTab();
		const stop = bindNetwork(tab.store);
		assertEquals(tab.store.get().online, false, "the first report is the device's own");
		dispatchEvent(new Event("online"));
		assertEquals(tab.store.get().online, true);
		dispatchEvent(new Event("offline"));
		assertEquals(tab.store.get().online, false);
		stop();
		dispatchEvent(new Event("online"));
		assertEquals(tab.store.get().online, false, "a stopped binding hears nothing");
		tab.store.dispose();
	});
});
