// What every phase of a page proof needs to drive the page itself: saying a
// line, opening a direct message, waiting for a bubble, leaving, pressing
// through the join card, reading the contrast of ink actually drawn on a
// bubble, and proving the page kept itself instead of reloading. Failing,
// ports, paths, and waiting come from the files that own them.
//
// A proof is one conversation driven in order, so these are the only things
// shared across its phases. Everything else a phase needs, it is handed.
import { errors, type Locator, type Page } from "playwright";
import { inkContrast } from "../support/ink_contrast.ts";
import { fail } from "../support/fail.ts";
import { takesPress } from "../support/takes_press.ts";
import { delay, until } from "../support/wait.ts";
import { factDmDirect, factDmRelay } from "../../lib/text/conversation.ts";
import { LOCAL_REFUSALS } from "../../lib/text/local_refusals.ts";

/** Mark the page, so a later `keptItself` proves it kept itself instead of
 * reloading, which would drop the mark. */
export async function markKept(tab: Page): Promise<void> {
	await tab.evaluate(() => Reflect.set(window, "keptWithoutReload", true));
}
export async function keptItself(tab: Page): Promise<boolean> {
	return await tab.evaluate(() => Reflect.get(window, "keptWithoutReload")) === true;
}

/** Keep every notice the page tells, because a toast leaves on its own a few
 * seconds after it is shown, and a failure dump that reads `#toasts` after a
 * scene timed out finds it empty. Installed before the tab's first load, so
 * every document the tab opens is watched. The page moves the region into an
 * open modal, so the observer watches the document and reads the region
 * fresh on each change. The dump reads `proofNotices`. */
export async function recordNotices(tab: Page): Promise<void> {
	await tab.addInitScript(() => {
		const told: string[] = [];
		(globalThis as { proofNotices?: string[] }).proofNotices = told;
		new MutationObserver(() => {
			const text = document.getElementById("toasts")?.textContent ?? "";
			if (text !== "" && told[told.length - 1] !== text) told.push(text);
		}).observe(document, { subtree: true, childList: true, characterData: true });
	});
}

/** Measure hovered ink against every painted ancestor, including opaque file
 * chips inside a gradient bubble. The shared contrast owner handles browser
 * colour syntax and alpha. No descendant skips its actual ground. */
export async function bubbleInkContrast(
	page: Page,
	selector: string,
): Promise<{ ratio: number } | { why: string }> {
	await page.hover(selector);
	return await inkContrast(page, selector) ?? { why: `${selector} has no measurable painted ground` };
}

/** Fill a field of the join card and wait until it holds what was filled.
 *
 * These fields are controlled: the driver writes the element's value and
 * dispatches an input event, and the page answers by putting the value it holds
 * back. A render landing between those two (a settling join, a directory
 * arriving) restores the old text under the write, and the event that follows
 * carries the restored value rather than the intended one. Nobody typing sees
 * this, because a keystroke is one event with a render either side of it. A
 * driver filling forty characters at once is the only thing fast enough.
 *
 * So a fill is not done when `fill` returns, it is done when the field agrees.
 * A write the page put its own value back over is gone, and no amount of
 * waiting brings it back, so the recovery is to write it again: the render
 * that landed on top has landed, and the next attempt has the field to itself.
 * Bounded, because a field that will not take a value after several tries is a
 * defect rather than a race, and it should say so instead of spinning. It says
 * it where it happened, too: this was first met as a join that timed out sixty
 * seconds later, twice, reported against a card still holding the previous
 * address and nobody able to reproduce it.
 */
export async function fillSettled(tab: Page, selector: string, value: string): Promise<void> {
	const holds = ({ selector, value }: { selector: string; value: string }) => {
		const field = document.querySelector(selector);
		return (field instanceof HTMLInputElement || field instanceof HTMLTextAreaElement) && field.value === value;
	};
	for (let attempt = 0; attempt < 5; attempt++) {
		await tab.fill(selector, value);
		const took = await tab
			.waitForFunction(holds, { selector, value }, { timeout: 2_000 })
			.then(() => true, () => false);
		if (took) return;
	}
	fail(`filling ${selector} with ${JSON.stringify(value)} did not take; the field kept what it had`);
}

/** During a layout change or reconnection the field may still be inert.
 * Playwright can deliver a key elsewhere or fill without an input event. */
export function activeComposer(tab: Page): Locator {
	return tab.locator("[data-sendable] #line:not([inert] *)");
}

/** Type `text` into the composer and send it. */
export async function say(tab: Page, text: string): Promise<void> {
	const composer = activeComposer(tab);
	await composer.fill(text);
	await composer.press("Enter");
}

const lineMenuLabel = /^More for this message/;

/** A line's Edit action proves receipt settlement. History can regroup the
 * line while its receipt arrives, replacing the bubble and closing its menu. */
export async function waitForPostedLine(tab: Page, text: string): Promise<void> {
	const bubble = tab.locator(".row.mine .bubble").filter({ hasText: text });
	const mark = bubble.getByLabel(lineMenuLabel);
	const closed = mark.and(bubble.locator('[aria-expanded="false"]'));
	const opened = mark.and(bubble.locator('[aria-expanded="true"]'));
	const edit = tab.locator(".line-menu").getByRole("menuitem", { name: "Edit", exact: true });
	const deadline = Date.now() + 30_000;
	await until(
		async () => {
			if (await closed.count() === 1) await openLineMenu(bubble, deadline);
			return await opened.isVisible() && await edit.isVisible();
		},
		`the Edit action for ${JSON.stringify(text)}`,
		deadline - Date.now(),
	);
	await tab.keyboard.press("Escape");
}

/** Open the menu beside a line. Its mark shows only while the pointer is on
 * the bubble, and a log that is still taking lines can move the bubble out
 * from under a pointer that has stopped. A click that started by then waits
 * its whole deadline for a mark that will not show again. A reader moves the
 * pointer back, so each attempt aims at the bubble afresh. */
export async function openLineMenu(bubble: Locator, deadline = Date.now() + 30_000): Promise<void> {
	const mark = bubble.getByLabel(lineMenuLabel);
	let missed: unknown = null;
	do {
		await bubble.hover({ timeout: Math.max(1, deadline - Date.now()) });
		try {
			await mark.click({ timeout: Math.min(2_000, Math.max(1, deadline - Date.now())) });
			return;
		} catch (error) {
			if (!(error instanceof errors.TimeoutError)) throw error;
			missed = error;
		}
	} while (Date.now() < deadline);
	throw missed;
}

/** Press the direct-message control beside `peer` in the member list and wait
 * until that conversation is the selected rail row and its composer is live.
 * The title alone names the destination while the conversation is still being
 * opened, over the previous conversation's composer, so it proves nothing about
 * where the next line goes. The control is there only once `peer` is both in
 * the roster and advertised as reachable for direct messages. */
export async function openDmTo(tab: Page, peer: string): Promise<void> {
	const button = tab.locator(`#members li:has-text("${peer}") button.dm-btn`);
	await button.waitFor({ state: "visible", timeout: 60_000 });
	await button.click();
	await directOpened(tab, peer);
}

/** The direct line to `peer` is the open conversation and takes a message. A
 * press only starts the opening. The conversation the reader was in keeps its
 * own composer meanwhile, so an enabled composer alone proves nothing. */
export async function directOpened(tab: Page, peer: string, timeout = 30_000): Promise<void> {
	await tab.waitForFunction(
		(peer) =>
			[...document.querySelectorAll("li.here .dm-open .rname")].some((name) =>
				name.textContent?.trim() === peer
			) &&
			(document.getElementById("roomName")?.textContent ?? "").trim() === peer &&
			(() => {
				const line = document.getElementById("line");
				return line instanceof HTMLTextAreaElement && line.matches("[data-sendable] #line");
			})(),
		peer,
		{ timeout },
	);
}

/** Wait for a bubble containing `text` to render in `tab`. On timeout, dump the
 * page's #log so the failure says what the page actually showed. */
export async function awaitBubble(tab: Page, text: string, who: string): Promise<void> {
	await tab.waitForFunction(
		(t) => [...document.querySelectorAll(".bubble")].some((b) => b.textContent?.includes(t)),
		text,
		{ timeout: 30_000 },
	).catch(async () => {
		const log = (await tab.textContent("#log").catch(() => "?")) ?? "?";
		console.error(`  [${who} #log] ${JSON.stringify(log)}`);
		fail(`${who} never rendered "${text}"`);
	});
}

/** Leave a room its card asks about first, because nobody else is in it and
 * leaving deletes it. */
export async function confirmRoomDeletion(tab: Page, room: string): Promise<void> {
	await tab.click("#convcardLeave", { timeout: 10_000 })
		.catch(() => fail(`leaving ${JSON.stringify(room)} did not ask before deleting it`));
}

/** End the conversation on screen from its title. On a wide screen the title's
 * mark asks in that conversation's card. A phone or touch screen draws no mark,
 * so this opens the card from the name and asks there. This confirms, and
 * returns once the card is closing.
 *
 * The page refuses a leave while a change this tab made to the same
 * conversation is unfinished, such as a line whose receipt has not settled.
 * The card says the refusal under its control and changes nothing, so this
 * confirms again until the page accepts. It fails after thirty seconds. */
export async function confirmTitleLeave(tab: Page): Promise<void> {
	if (await tab.locator("#leaveBtn").isVisible()) {
		await tab.click("#leaveBtn");
	} else {
		await tab.click("#roomAbout");
		await tab.locator("dialog[open]").locator("#convcardLeaveAsk, #dircardLeaveAsk").click();
	}
	// A card stops being `open` when it starts to close, so its control counts
	// only while the card stands.
	const commit = tab.locator("dialog[open]").locator("#convcardLeave, #dircardLeave");
	await commit.waitFor({ state: "visible", timeout: 10_000 });
	const refusals = tab.locator('#convcardLeaveWhy, #dircardLeaveWhy, .toast[data-kind="failure"]');
	const blocked = tab.locator("#convcardLeaveWhy, #dircardLeaveWhy")
		.filter({ hasText: LOCAL_REFUSALS["change-blocked"].summary });
	const deadline = Date.now() + 30_000;
	let presses = 0;
	// Whether the last press is unanswered: the card stands, and shows no
	// refusal of it.
	let pressed = false;
	while (await commit.isVisible()) {
		if (Date.now() > deadline) {
			const told = (await refusals.allTextContents()).join(" | ") || "nothing";
			fail(
				`the conversation's card stayed open for thirty seconds (presses of its leave control: ${presses}), ` +
					`and the page now says ${told}`,
			);
		}
		// A press clears the refusal it meets before it runs, so one that stands
		// beside an idle control answers the last press.
		if (pressed && await blocked.isVisible() && await commit.isEnabled({ timeout: 1_000 }).catch(() => false)) {
			pressed = false;
		} else if (!pressed) {
			// The card can close under a press. One that does not land is looked at
			// again and never counted.
			pressed = await commit.click({ timeout: 1_000 }).then(() => true, () => false);
			if (pressed) presses += 1;
		}
		await delay(50);
	}
}

/** Press the join card's one act until it is offering the room question, or
 * the restored session has already entered the room this card asked for.
 *
 * The card asks for the directory first and the room after, so an address this
 * tab has not reached takes two presses: one that reaches it, and one that
 * joins. A directory already reached needs no first press, which is why this
 * looks at what the button says rather than counting. It returns once the room
 * field is there to be typed into. The caller presses Join itself when this
 * returns `question`. A card that already names the room finishes the whole
 * request on that one press: the directory is reached and the room entered
 * before the press is over, and the same happens when a reconnect restores an
 * existing membership. Callers that have already named the room pass it so
 * that exact outcome is what is accepted, and not an unrelated selection.
 *
 * Neither answer is known while the press is still running. The room field
 * draws the moment the directory is reached, ahead of the join the same press
 * goes on to make, so a reader who took that frame as the question pressed a
 * button that was busy and then gone. */
export async function reachDirectoryOnCard(
	tab: Page,
	expectedRoom?: string,
): Promise<"question" | "joined"> {
	const label = async () => ((await tab.textContent("#joinBtn")) ?? "").trim();
	if (await label() !== "Connect") return "question";
	await tab.click("#joinBtn");
	await tab.waitForFunction(
		({ expectedRoom, takesPress }) => {
			const lineEnabled = () => {
				const line = document.getElementById("line");
				return line instanceof HTMLTextAreaElement && line.matches("[data-sendable] #line");
			};
			const button = document.getElementById("joinBtn");
			if (!(button instanceof HTMLButtonElement)) {
				return expectedRoom !== null &&
					(document.getElementById("roomName")?.textContent ?? "").trim() === expectedRoom &&
					lineEnabled();
			}
			// Progress is delayed, so readiness follows the control: a busy one
			// is still pressing.
			if (!button.matches(takesPress)) return false;
			const room = document.getElementById("room");
			if (room instanceof HTMLElement && room.offsetParent !== null) return true;
			return expectedRoom !== null &&
				(document.getElementById("roomName")?.textContent ?? "").trim() === expectedRoom &&
				lineEnabled();
		},
		{ expectedRoom: expectedRoom ?? null, takesPress },
		{ timeout: 60_000 },
	).catch(async () =>
		fail(
			"connecting to the directory never offered the room question: " +
				JSON.stringify(
					await tab.evaluate(() => {
						const screen = document.getElementById("joinScreen");
						const room = document.getElementById("room");
						return {
							button: document.getElementById("joinBtn")?.textContent?.trim() ?? "",
							refused:
								document.querySelector("#joinForm .said[data-kind=failure]:not(:empty)")?.textContent
									?.trim() ?? "",
							path: location.pathname + location.search + location.hash,
							appClass: document.getElementById("app")?.className ?? "",
							screenHidden: screen?.hidden ?? null,
							roomHidden: room?.closest<HTMLElement>("[hidden]")?.id ?? null,
							roomValue: room instanceof HTMLInputElement ? room.value : null,
							open: document.getElementById("roomName")?.textContent?.trim() ?? "",
						};
					}),
				),
		)
	);
	return await tab.locator("#room").isVisible() ? "question" : "joined";
}

/** The open direct line's card says `want` as its path over the `route`
 * transport, read from the live session after the card opens, and the card
 * is closed again. The transport marker is what proves the read happened,
 * because the words alone could come from any route with the same wording. */
export async function pathSaid(tab: Page, want: string, route: string): Promise<void> {
	await tab.click("#roomAbout");
	await tab.waitForFunction(
		([want, route]) => {
			const path = document.getElementById("convcardPath");
			return path?.textContent === want && path.dataset.route === route;
		},
		[want, route],
		{ timeout: 10_000 },
	).catch(async () => {
		const said = await tab.evaluate(() => {
			const path = document.getElementById("convcardPath");
			return path == null ? null : [path.textContent, path.dataset.route];
		}).catch(() => null);
		fail(`the direct line's card said its path is ${JSON.stringify(said)}, not ${JSON.stringify([want, route])}`);
	});
	await tab.click("#convcardClose");
	await tab.waitForSelector("#convcardPath", { state: "detached", timeout: 10_000 });
}

/** The route the open direct line's card names, read from the live session
 * after the card opens, and the card is closed again: `webrtc` or
 * `noise-relay`, with the words the card says for that route. A card that
 * names neither, or says one route's words over the other's marker, fails. */
export async function pathTaken(tab: Page): Promise<string> {
	const routes: Record<string, string> = { "webrtc": factDmDirect, "noise-relay": factDmRelay };
	await tab.click("#roomAbout");
	const said = await tab.waitForFunction(
		(routes) => {
			const path = document.getElementById("convcardPath");
			const route = path?.dataset.route ?? "";
			return route in routes && path?.textContent === routes[route] ? route : null;
		},
		routes,
		{ timeout: 10_000 },
	).then((handle) => handle.jsonValue()).catch(async () => {
		const said = await tab.evaluate(() => {
			const path = document.getElementById("convcardPath");
			return path == null ? null : [path.textContent, path.dataset.route];
		}).catch(() => null);
		fail(`the direct line's card said its path is ${JSON.stringify(said)}, which names no route`);
	});
	await tab.click("#convcardClose");
	await tab.waitForSelector("#convcardPath", { state: "detached", timeout: 10_000 });
	return String(said);
}

/** The directory conversation's title opens the existing directory card. */
export async function openDirectoryCard(tab: Page): Promise<void> {
	// Exit transitions retain the previous card after close(). Its painted
	// title cannot prove that this press opened the selected directory's card.
	await tab.waitForSelector("#dircardTitle", { state: "detached", timeout: 10_000 });
	await tab.click("#roomAbout");
	// The card's facts load the first time it opens.
	await tab.waitForSelector('dialog[aria-labelledby="dircardTitle"]:modal:not([inert]) .dirfacts', {
		timeout: 10_000,
	})
		.catch(() => fail("the directory conversation's title did not open its card"));
}

/** Pressing a rail control that names a directory, a row's caption or a
 * directory's own row, selects that directory's conversation. */
export async function showDirectoryFromCaption(tab: Page, caption: Locator): Promise<void> {
	const said = (await caption.getAttribute("aria-label")) ?? "";
	await caption.click();
	await tab.waitForFunction(
		(said) => {
			if (location.pathname !== "/directory") return false;
			const name = document.getElementById("roomName")?.textContent ?? "";
			return name !== "" && said.includes(name);
		},
		said,
		{ timeout: 10_000 },
	).catch(() => fail(`clicking a directory caption did not open that directory's conversation: ${said}`));
}

/** Pressing a rail caption, then the title, opens the directory card. */
export async function openDirectoryCardFromCaption(tab: Page, caption: Locator): Promise<void> {
	await showDirectoryFromCaption(tab, caption);
	await openDirectoryCard(tab);
}

/** Settings names the directory. The button opens that conversation, and the
 * title chip opens the card. */
export async function openDirectoryCardFromSettings(tab: Page): Promise<void> {
	await tab.click("#settingsAboutDir");
	await tab.waitForSelector("#settingsTitle", { state: "hidden", timeout: 10_000 })
		.catch(() => fail("Settings stayed up instead of opening the directory"));
	await tab.waitForFunction(
		() => location.pathname === "/directory" && new URLSearchParams(location.hash.slice(1)).get("dir") === null,
		undefined,
		{ timeout: 10_000 },
	).catch(() => fail("Settings did not open this directory"));
	await openDirectoryCard(tab);
}

/** Step back and forward again. The card holding `held` stands over the page,
 * and moving the page leaves it open. */
export async function outlastsBackAndForward(tab: Page, held: string): Promise<void> {
	const from = await tab.evaluate(() => location.href);
	await tab.evaluate(() => history.back());
	await tab.waitForFunction((was) => location.href !== was, from, { timeout: 10_000 });
	await tab.evaluate(() => history.forward());
	await tab.waitForFunction((was) => location.href === was, from, { timeout: 10_000 });
	await tab.waitForTimeout(300);
	if (await tab.locator(held).count() === 0) fail(`back and forward to ${from} closed ${held}`);
}
