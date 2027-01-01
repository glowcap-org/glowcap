// Joining a room from a fresh browser tab, the way every browser proof starts.
//
// Each tab gets a context of its own, so two members never share a nickname or
// a workspace through localStorage. The page's own errors and warnings are
// mirrored into the proof's output, because a scene that times out otherwise
// reports only the selector it never saw while the page has been saying what
// went wrong the whole time.

import type { Browser, BrowserContext, Page } from "playwright";

import { fail } from "./fail.ts";
import { reachDirectoryOnCard } from "../scenes/harness.ts";
import { establishLocalSession } from "./session_setup.ts";
import { acquireTraceCapability } from "../trace/viewer.ts";

/** The room every proof joins unless it says otherwise. */
export const ROOM = "lobby";

interface JoinOptions {
	/** The room to enter. */
	room?: string;
	/** A query string for the page address, such as `?dm=webrtc`, which picks
	 * the transport the tab advertises for direct messages. */
	query?: string;
	/** Acquire this exact trace capability before joining. */
	trace?: string;
	/** Press through the join card's directory question before naming the
	 * room. A locator is pasted into the card first, the way a visitor to
	 * somebody else's room arrives. `null` presses through for the page's own
	 * directory. Left out, the card is expected to offer the room directly. */
	directory?: string | null;
	viewport?: { width: number; height: number };
	/** The device scale the tab renders at. A tab that is filmed takes the
	 * scale its browser was launched to film at, the site video's
	 * `filmArgs`. */
	scale?: number;
	/** A context the caller made, for a tab that needs more than a viewport
	 * and a scale, such as a filmed tab in the face its film is in. The tab
	 * takes the context's own viewport and scale, so this excludes those two. */
	context?: BrowserContext;
}

/** Open a fresh tab on the page served at `port`, join a room as `nick`, and
 * return the tab once its composer is live: the room session is up and the
 * tab can register for direct messages. `tab.context()` is the context to
 * close when that member leaves for good. */
export async function joinAs(browser: Browser, port: number, nick: string, options: JoinOptions = {}): Promise<Page> {
	if (options.context != null && (options.viewport != null || options.scale != null)) {
		throw new Error("joinAs takes a viewport and scale or a context, not both");
	}
	const context = options.context ?? await browser.newContext({
		...(options.viewport != null && { viewport: options.viewport }),
		...(options.scale != null && { deviceScaleFactor: options.scale }),
	});
	const tab = await context.newPage();
	tab.on("pageerror", (error) => console.error(`  [${nick} page error]`, error.message));
	tab.on("console", (message) => {
		if (message.type() === "error" || message.type() === "warning") {
			console.error(`  [${nick} console.${message.type()}]`, message.text());
		}
	});
	await tab.goto(`http://127.0.0.1:${port}/${options.query ?? ""}`);
	await establishLocalSession(tab);
	if (options.trace != null) await acquireTraceCapability(tab, options.trace);
	if (options.directory !== undefined) {
		if (options.directory !== null) await tab.fill("#joinAddressField", options.directory);
		await tab.fill("#nick", nick);
		await reachDirectoryOnCard(tab);
	} else {
		await tab.fill("#nick", nick);
	}
	await tab.fill("#room", options.room ?? ROOM);
	// A join that succeeds never tells its member their name is taken. The
	// directory announces the registration this join makes, and the card must
	// not read its own name back as somebody else's. What the card said about
	// the name before the press is not the join's doing, so the watch starts at
	// the press. It ends with the card.
	await tab.evaluate(() => {
		const said = () => document.getElementById("nickSaid")?.textContent ?? null;
		let watching = false;
		document.addEventListener("click", (press) => {
			if (watching || !(press.target instanceof Element) || press.target.closest("#joinBtn") == null) return;
			watching = true;
			let stood = said();
			new MutationObserver((_, watch) => {
				const now = said();
				if (now != null && now !== stood) document.documentElement.dataset.proofNickRefusal = now;
				stood = now;
				if (document.getElementById("joinScreen") == null) watch.disconnect();
			}).observe(document.body, { childList: true, subtree: true, characterData: true });
		}, { capture: true });
	});
	await tab.click("#joinBtn");
	await tab.waitForSelector("[data-sendable] #line", { timeout: 60_000 }).catch(async () => {
		const status = await tab.textContent("#status").catch(() => "?");
		fail(`${nick} never joined; status="${status}"`);
	});
	const refused = await tab.evaluate(() => document.documentElement.dataset.proofNickRefusal ?? null);
	if (refused != null) fail(`${nick} joined and was told on the way: ${JSON.stringify(refused)}`);
	return tab;
}
