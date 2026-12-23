// The end of the opening screen.
//
// page.html puts a screen up on the first parse, because a page that draws
// itself has nothing to show until its script has run. Taking that screen down
// is all this module does, and the only interesting part is when.
//
// The bundle starting to run is the wrong moment. It is a moment the reader
// cannot tell apart from arrival, and yet nothing they came for is there yet:
// the peer opens in the browser, dials the room server, and only then is there a
// list of live rooms to browse or a room to enter. Handing over there would
// swap one wait for another and present it as the page.
//
// So the screen stays up until the peer's first attempt has settled, whichever
// way it settled. Either it reached the room server, and the page opens with its
// rooms already listed, or it did not, and the interface takes over saying so in
// the line under the rail. What must not happen is the screen outliving the
// answer, which is why the other end is here too: a render that crashed hands
// over immediately, because a card explaining a crash to a reader who cannot see
// it is not an explanation.

import * as store from "./store.ts";
import { clearBootDelay, firstBootNote, restoreBootAside } from "./boot_note.ts";
import type { MarkLive } from "../../../../ui/mark/live.ts";
import type { PageProjection } from "./store/projection.ts";
import { pageBase, pagePath, reloadPage } from "./page_base.ts";
import { bootReload } from "../../lib/text/session.ts";

/** The two states this module puts the document in. `running` closes the window
 * in which page.html's watcher may call the page lost; `done` is the last word
 * on the screen, and the rooms stylesheets draw the fade from it. `leaving` is
 * a reload that has already committed: the same sheet covers the outgoing page
 * so a session that is over cannot flash a crash card on the way out. */
const RUNNING = "running";
const HANDED_OVER = "done";
const LEAVING = "leaving";

/** How long to wait for the fade's own end before taking the screen down
 * anyway. Comfortably past the stylesheet's `.3s`, so it never cuts a fade
 * short, and short enough that a reader whose browser sent no event is not left
 * looking at a sheet over a page that is ready. */
const HANDOVER_FLOOR_MS = 500;

/** How long a page that is ready waits for the mark to finish its play. */
const MARK_WAIT_MS = 4_000;

/** How long the screen waits for the open room to rejoin once the session has
 * answered. A room whose server is slower than this is drawn joining. */
const REJOIN_WAIT_MS = 1_500;

type RoomsOpeningReadiness = "controller-snapshot" | "directory-attempt";

/** Whether the wait this screen covers is over: the page's first attempt at a
 * room server has come back, connected or not.
 *
 * Any directory answering ends the wait. The screen covers reaching a server at
 * all, not the health of every one this tab may go on to hold. */
function settled(projection: PageProjection): boolean {
	return store.anyDirSettled(projection);
}

/** The document element this module stamps, when a document exists. */
function bootRoot(): HTMLElement | null {
	return typeof document === "undefined" ? null : document.documentElement;
}

/** Whether the page has already been handed over. The states run one way, so
 * whichever end of the wait got here first has the last word: a crash that hands
 * over early must not be followed back into a screen by the entry module
 * reporting, a moment later, that it finished running. A committed reload is
 * already past that decision. Stamping `done` over `leaving` would take the
 * cover down and let a crash card flash on the way out. */
function handedOver(): boolean {
	const boot = bootRoot()?.dataset.boot;
	return boot === HANDED_OVER || boot === LEAVING;
}

// Keep the parsed opening screen for moves that navigate to a new document.
// Its fixed layout is the same on both sides of that navigation.
let openingScreen: HTMLElement | null = null;
let handoffDialog: HTMLDialogElement | null = null;
let returnFocus: HTMLElement | null = null;
let waitingForControl: MutationObserver | null = null;

export function coverForReload(): void {
	const root = bootRoot();
	if (root == null) return;
	if (root.dataset.boot === LEAVING) return;
	waitingForControl?.disconnect();
	waitingForControl = null;
	if (openingScreen) returnFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
	root.dataset.boot = LEAVING;
	if (openingScreen !== null) {
		// The next document's first frame, so the reload changes nothing on
		// screen: its first line, and the box its mark has not drawn in yet.
		const note = openingScreen.querySelector(".boot-note");
		if (note) note.textContent = firstBootNote;
		clearBootDelay(openingScreen);
		restoreBootAside(openingScreen);
		// Attach may start inside Settings' modal. Only the top native dialog
		// is exposed to assistive technology until that modal closes.
		handoffDialog = document.createElement("dialog");
		handoffDialog.className = "boot-handoff";
		handoffDialog.setAttribute("aria-labelledby", "bootNote");
		handoffDialog.addEventListener("cancel", (event) => event.preventDefault());
		// The browser closes it on a repeated Escape all the same.
		handoffDialog.addEventListener("close", ({ target }) => {
			if (target === handoffDialog && !handoffDialog?.open) handoffDialog?.showModal();
		});
		handoffDialog.append(openingScreen);
		document.body.append(handoffDialog);
		handoffDialog.showModal();
	}
}

/** Whether a committed reload's cover is up. A crash surface must not paint a
 * card or stamp `done` over this sheet. */
export function coveringReload(): boolean {
	return bootRoot()?.dataset.boot === LEAVING;
}

/** Drop an address that cannot mean anything until a session is chosen.
 *
 * Operations is session authority drawn as a page, so arriving there without
 * one has nothing to show, and reopening it after a leave is what
 * `standAtFront` was written for. A room or directory address is the opposite:
 * it is a reader following a link somebody sent them, and it has to survive
 * choosing a session so that choosing one puts them where the link pointed.
 *
 * The leave itself already stands at the front through
 * `finishCoveredReload`, so this is only about what a *cold* arrival keeps. */
export function standAtFrontOfPrivilegedAddress(): void {
	if (typeof location === "undefined") return;
	if (!pagePath().startsWith("/ops")) return;
	standAtFront();
}

/** A session that is over must not reopen on a room or `/ops`. Search and hash
 * still preserve this tab's page configuration. The entry keeps its place in the
 * tab's history, which Back counts from, and nothing else, so the page reads this
 * front as one it started on, not one a reader chose. */
function standAtFront(): void {
	if (typeof location === "undefined" || typeof history === "undefined") return;
	const url = new URL(location.href);
	if (pagePath(url.pathname) === "/") return;
	url.pathname = pageBase().pathname;
	const place: unknown = history.state?.idx;
	history.replaceState(place == null ? null : { idx: place }, "", `${url.pathname}${url.search}${url.hash}`);
}

/** Unload a page that is already covered. `toFront` drops the last place so the
 * next parse opens session choice rather than Operations. */
export function finishCoveredReload(toFront = false): void {
	if (toFront) standAtFront();
	reloadPage();
}

/** Unload a covered page whose move has already committed. The selection or
 * setting landed, so the page must reload even when its session's teardown
 * refuses: reporting that refusal as the move's failure would leave a stopped
 * session behind the button, and every retry would meet "This workspace is
 * closed". The pagehide handler in main.tsx retries the close as the page
 * goes. */
export async function finishCommittedMove(close: () => Promise<void>, toFront = false): Promise<void> {
	try {
		await close();
	} catch {
		// best-effort: the reload discards this page's handles, and pagehide
		// retries the close on the way out.
	}
	finishCoveredReload(toFront);
}

/** Reload the running page, covering it first so the outgoing tree cannot flash. */
export function reloadNow(): void {
	coverForReload();
	finishCoveredReload();
}

/** Persist refused after the sheet went up: the page is staying, so put the
 * document back in the handed-over state the running interface already had. */
export function uncoverReload(): void {
	const root = bootRoot();
	if (root == null || root.dataset.boot !== LEAVING) return;
	root.dataset.boot = HANDED_OVER;
	const under = document.getElementById("root");
	if (under !== null) under.inert = false;
	stopOpeningMark();
	handoffDialog?.close();
	handoffDialog?.remove();
	handoffDialog = null;
	// React can commit the enabled control after the next paint. Only return
	// focus while the user has not moved it elsewhere.
	const opener = returnFocus;
	if (opener) {
		const restore = () => {
			if (returnFocus !== opener) return;
			waitingForControl?.disconnect();
			waitingForControl = null;
			if (coveringReload()) return;
			returnFocus = null;
			if (!opener.isConnected) return;
			const focused = document.activeElement;
			if (focused !== document.body && focused !== opener && focused !== opener.closest("dialog")) return;
			if (opener.matches(":disabled")) {
				returnFocus = opener;
				waitingForControl = new MutationObserver(restore);
				waitingForControl.observe(opener, { attributes: true, attributeFilter: ["disabled"] });
				return;
			}
			opener.focus({ preventScroll: true });
		};
		requestAnimationFrame(restore);
	}
}

/** A required chunk or boot step failed while the opening screen was still
 * up. `import()` rejects rather than firing `window.onerror`, so page.html's
 * watcher would never hear it and the splash would sit forever. The page ran,
 * so it says why, with one act: `backToSetup` forgets the session this tab
 * chose, and the reload then shows setup, because a reload alone would retry
 * the same remembered choice. It answers the refusal to show when the choice
 * could not be forgotten. On a tab that has chosen none, `backToSetup` is null
 * and the one act left is to reload. */
export function pageDidNotOpen(reason: string, backToSetup: (() => string | null) | null): void {
	console.error("rooms: the page did not finish opening:", reason);
	const root = bootRoot();
	if (root == null) return;
	const boot = root.dataset.boot;
	if (boot !== "opening" && boot !== RUNNING) return;
	const failed = document.querySelector("#boot .boot-failed");
	const why = failed?.querySelector(".boot-failed-why");
	if (why != null) why.textContent = reason;
	const act = failed?.querySelector(".boot-setup");
	if (act != null) {
		if (backToSetup == null) act.textContent = bootReload;
		act.addEventListener("click", () => {
			const refused = backToSetup?.() ?? null;
			if (refused == null) {
				reloadPage();
				return;
			}
			// The choice is still kept, so the screen says why and the one act
			// left is to reload once the browser lets it go.
			if (why != null) why.textContent = refused;
			act.textContent = bootReload;
			act.addEventListener("click", reloadPage, { once: true });
		}, { once: true });
	}
	root.dataset.boot = "failed";
}

/** The opening screen's mark, from the moment the bundle asks for it: the
 * promise of one, then the one it got, or null where this browser has no
 * device to draw it with. Held so handover can stop it, and so the wait for
 * one assembled beat can ask it rather than a stylesheet. */
let openingMark: Promise<MarkLive | null> = Promise.resolve(null);

/** Start the opening screen's mark: the shader mushroom, looping its play in
 * the box page.html left for it.
 *
 * The box is empty until this runs. The mark is drawn by code, so nothing
 * can draw it before the code arrives, and the mark growing up out of the
 * ground is how its arrival reads. Called from the entry module rather than
 * at import, because asking for a device is asynchronous and the screen must
 * not wait on it to be a screen.
 *
 * The shader is fetched here rather than imported at the top, so that the
 * WGSL and its driver are their own chunk: the opening screen exists to be on
 * screen before anything else has loaded, and the mark has no business in the
 * bytes it waits on. */
export function startOpeningMark(
	load: () => Promise<Pick<typeof import("../../../../ui/mark/live.ts"), "start">> = () =>
		import("../../../../ui/mark/live.ts"),
): void {
	if (typeof document === "undefined") return;
	const box = document.querySelector<HTMLElement>("#boot .boot-mark");
	if (box === null) return;
	openingMark = load().then((m) => m.start(box, "loop")).then((mark) => {
		// The screen may already be gone by the time a device arrives.
		if (mark !== null && (!box.isConnected || bootRoot()?.dataset.boot === HANDED_OVER)) {
			mark.stop();
			return null;
		}
		return mark;
	}).catch(() => {
		// best-effort: a chunk that will not load is an opening screen with an
		// empty box where its mark would be, and nothing else about the page
		// turns on that.
		return null;
	});
}

function stopOpeningMark(): void {
	void openingMark.then((mark) => mark?.stop());
	openingMark = Promise.resolve(null);
}

export function handOffNow(): void {
	if (handedOver()) return;
	stopOpeningMark();
	document.documentElement.dataset.boot = HANDED_OVER;
	const under = document.getElementById("root");
	if (under !== null) under.inert = false;
	const boot = document.getElementById("boot");
	if (boot === null) return;
	openingScreen = boot;
	// The fade is the stylesheet's, and so is how long it lasts for a reader who
	// has asked for less motion: one place decides. It does depend on the event
	// being the screen's own. A transition ending anywhere inside it bubbles up
	// here too, and acting on one of those would snatch the screen away mid-fade,
	// which is the flash this whole arrangement is against.
	//
	// The timer is the floor under it. A transition that never *starts* fires no
	// `transitionend` at all (a zero duration, an ancestor that is not rendered,
	// a tab whose painting is throttled while it loads in the background) and
	// the screen covers the whole page, so the cost of the event not arriving is
	// the application sitting behind a sheet nobody can dismiss. Whichever of the
	// two lands first wins and cancels the other; the event stays the primary
	// signal, because it is the one that knows when the fade is done.
	const gone = (event?: TransitionEvent) => {
		if (event !== undefined && event.target !== boot) return;
		clearTimeout(floor);
		boot.removeEventListener("transitionend", gone);
		if (!coveringReload()) boot.remove();
	};
	boot.addEventListener("transitionend", gone);
	// Declared after the handler that clears it, which is safe because nothing
	// can run the handler until one of the two signals arrives.
	const floor = setTimeout(gone, HANDOVER_FLOOR_MS);
}

/** Run `fn` once the mark has assembled at least once.
 *
 * On a fast network the peer can answer before the lantern has lit, and a
 * screen that vanishes mid-play reads as a glitch, not a mark. The mark owns
 * its own play, so it is the one that says when a play has assembled: its
 * `assembled` settles at that beat, at once for a reader who asked for less
 * motion, and a browser with no mark to draw has nothing to wait through. A
 * mark that never arrives, such as a device request the browser leaves
 * unanswered, holds the page for `MARK_WAIT_MS` at most. */
function onceAssembled(fn: () => void): void {
	const limit = Promise.withResolvers<void>();
	const timer = setTimeout(limit.resolve, MARK_WAIT_MS);
	void Promise.race([openingMark.then((mark) => mark?.assembled), limit.promise]).then(() => {
		clearTimeout(timer);
		fn();
	});
}

/** Hand over to a page that waits on nothing but its reader, such as setup,
 * once the mark has assembled. A crash card takes the screen down at once. */
export function handOffOnceAssembled(): void {
	if (handedOver()) return;
	document.documentElement.dataset.boot = RUNNING;
	// The page stands unseen under the mark, where Tab must not reach it.
	const under = document.getElementById("root");
	if (under !== null) under.inert = true;
	onceAssembled(handOffNow);
}

/** Whether the room this tab has open is back, or never left: a room still
 * rejoining draws its log and members as they land, and the page would
 * rearrange itself under a reader who has just arrived. */
function rejoined(projection: PageProjection): boolean {
	const conv = store.activeConv(projection);
	return conv?.type !== "room" || conv.membership !== "joining";
}

/** Hold the screen until the controller has answered, the open room has
 * rejoined or had `REJOIN_WAIT_MS` to, and the mark has assembled once, then
 * hand over. An attached controller answers with its complete initial
 * snapshot. Unlike local reconstruction, that snapshot may correctly contain
 * no directory whose attempt could settle the store.
 *
 * The entry module calls this last to move the page out of the opening state
 * stamped by page.html, and therefore out of the reach of its watcher:
 * an error before this point is a page that never started and gets the
 * explanation, and an error after it belongs to the running page. */
export function handOffWhenReady(
	projection: PageProjection,
	readiness: RoomsOpeningReadiness,
	readyWithoutDirectory?: Promise<void>,
): void {
	if (handedOver()) return;
	document.documentElement.dataset.boot = RUNNING;
	let finishing = false;
	let stop = () => {};
	let rejoinDue: ReturnType<typeof setTimeout> | undefined;
	const finish = () => {
		if (finishing) return;
		finishing = true;
		stop();
		clearTimeout(rejoinDue);
		onceAssembled(handOffNow);
	};
	const check = () => {
		if (readiness !== "controller-snapshot" && !settled(projection)) return;
		if (rejoined(projection)) return finish();
		rejoinDue ??= setTimeout(finish, REJOIN_WAIT_MS);
	};
	stop = projection.subscribe(check);
	check();
	void readyWithoutDirectory?.then(() => {
		if (projection.get().dirs.size === 0) finish();
	});
}
