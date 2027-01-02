// A tap lands on the control drawn under the finger. On a touch screen a small
// control answers over an invisible margin out to the page's touch size
// (`--hit`, controls.css), and that margin may only reach into empty page,
// never over a neighbor a reader can see. Held on a phone with touch across
// the room, its two sheets, Settings, and every chapter of the parts catalog,
// where each control family stands in the clusters it is used in.

import type { Browser, Page } from "playwright";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { waitForFiniteAnimations } from "../support/animations.ts";
import { sidewaysReach } from "./sideways.ts";

/** Each control whose touch margin covers part of another control's drawn box,
 * within `root`, one line per pair: the margin's owner, then the neighbor. */
export function coveredNeighbors(tab: Page, root: string): Promise<string[]> {
	return tab.evaluate((root) => {
		type Box = { left: number; top: number; right: number; bottom: number };
		const scope = document.querySelector(root);
		if (scope == null) return [`no ${root} on the page`];
		const clip = (a: Box, b: Box): Box => ({
			left: Math.max(a.left, b.left),
			top: Math.max(a.top, b.top),
			right: Math.min(a.right, b.right),
			bottom: Math.min(a.bottom, b.bottom),
		});
		const area = (a: Box) => Math.max(0, a.right - a.left) * Math.max(0, a.bottom - a.top);
		const inside = (a: Box, b: Box) =>
			a.left >= b.left - 0.5 && a.top >= b.top - 0.5 && a.right <= b.right + 0.5 && a.bottom <= b.bottom + 0.5;
		const name = (el: Element) =>
			`${el.tagName.toLowerCase()}.${[...el.classList].join(".")}` +
			`[${(el.getAttribute("aria-label") ?? el.textContent ?? "").trim().slice(0, 20)}]`;
		const controls = [
			...scope.querySelectorAll<HTMLElement>(
				"button, a[href], input:not([type=hidden]), select, textarea, summary, [role=button]",
			),
		].filter((el) =>
			el.closest("[inert]") == null && el.checkVisibility({ visibilityProperty: true, opacityProperty: true }) &&
			getComputedStyle(el).pointerEvents !== "none" && area(el.getBoundingClientRect()) > 4
		);
		const reach = (el: HTMLElement): Box => {
			const drawn = el.getBoundingClientRect();
			let hit: Box = { left: drawn.left, top: drawn.top, right: drawn.right, bottom: drawn.bottom };
			const style = getComputedStyle(el);
			const padLeft = drawn.left + parseFloat(style.borderLeftWidth);
			const padTop = drawn.top + parseFloat(style.borderTopWidth);
			for (const pseudo of ["::before", "::after"]) {
				const cs = getComputedStyle(el, pseudo);
				if (cs.content === "none" || cs.position !== "absolute" || cs.pointerEvents === "none") continue;
				const left = padLeft + parseFloat(cs.left), top = padTop + parseFloat(cs.top);
				const margin = { left, top, right: left + parseFloat(cs.width), bottom: top + parseFloat(cs.height) };
				hit = {
					left: Math.min(hit.left, margin.left),
					top: Math.min(hit.top, margin.top),
					right: Math.max(hit.right, margin.right),
					bottom: Math.max(hit.bottom, margin.bottom),
				};
			}
			return shown(el, hit);
		};
		// What an ancestor clips is neither seen nor pressed: a margin past the
		// clip, and a row scrolled under the page's head.
		const shown = (el: HTMLElement, box: Box): Box => {
			for (let up = el.parentElement; up != null; up = up.parentElement) {
				const cs = getComputedStyle(up);
				if (cs.overflowX !== "visible" || cs.overflowY !== "visible") {
					box = clip(box, up.getBoundingClientRect());
				}
			}
			return box;
		};
		const covered: string[] = [];
		for (const owner of controls) {
			const drawn = owner.getBoundingClientRect();
			const hit = reach(owner);
			if (inside(hit, drawn)) continue;
			for (const neighbor of controls) {
				if (neighbor === owner || neighbor.contains(owner) || owner.contains(neighbor)) continue;
				const shared = clip(hit, shown(neighbor, neighbor.getBoundingClientRect()));
				if (area(shared) <= 1 || inside(shared, drawn)) continue;
				// Where the two are stacked, the one on top takes the tap, so the
				// margin covers the neighbor only where a finger there reaches it.
				const taken = [0.1, 0.5, 0.9].flatMap((fx) =>
					[0.1, 0.5, 0.9].map((fy) => ({
						x: shared.left + fx * (shared.right - shared.left),
						y: shared.top + fy * (shared.bottom - shared.top),
					}))
				).some(({ x, y }) => {
					if (x >= drawn.left && x <= drawn.right && y >= drawn.top && y <= drawn.bottom) return false;
					const top = document.elementFromPoint(x, y);
					return top != null && (top === owner || owner.contains(top));
				});
				if (taken) covered.push(`${name(owner)} covers ${name(neighbor)}`);
			}
		}
		return covered;
	}, root);
}

/** Every surface a phone reader reaches from a room, each measured while it
 * is in front, and a sheet once it has finished sliding in: the room, the rooms list, the roster sheet, Settings,
 * and the parts catalog. */
async function coveredOnPhone(tab: Page): Promise<string[]> {
	const covered: string[] = [];
	const measure = async (where: string, root: string) => {
		for (const line of [...await coveredNeighbors(tab, root), ...await sidewaysReach(tab, root)]) {
			covered.push(`${where}: ${line}`);
		}
	};
	const listed = ".app.show-list", opened = ".app.members-open";
	await measure("room", "body");
	await tab.click("#roomsRailToggle");
	await tab.waitForSelector(listed);
	await waitForFiniteAnimations(tab);
	await measure("rooms list", "body");
	// The count and the leave mark have separate slots on touch screens,
	// including when a keyboard is attached.
	await tab.keyboard.press("Tab");
	await tab.locator("#roomList .room-open").first().focus();
	await waitForFiniteAnimations(tab);
	await tab.locator("#roomList li.here").evaluate((row) => {
		if (!row.matches(":has(:focus-visible)")) throw new Error("the rail did not take keyboard focus");
		for (const part of [".rcount", ".room-leave"]) {
			if (getComputedStyle(row.querySelector(part)!).opacity !== "1") {
				throw new Error(`touch rail lost ${part} under keyboard focus`);
			}
		}
	});
	await tab.click("#cover");
	await tab.waitForSelector(listed, { state: "detached" });
	await tab.click("#membersToggle");
	await tab.waitForSelector(opened);
	await waitForFiniteAnimations(tab);
	await measure("roster", "body");
	await tab.keyboard.press("Escape");
	await tab.waitForSelector(opened, { state: "detached" });
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await measure("settings", "dialog[open]");
	await tab.click("#helpBtn");
	await tab.click("#helpGlossaryTab");
	await tab.click("#glossarySecret");
	await tab.waitForSelector("#kitchenSink").catch(() => fail("Help did not open the parts catalog on a phone"));
	await measure("catalog", "#kitchenSink");
	return covered;
}

/** A tap on Send should submit once and leave the caret ready for another line. */
async function sendByTouch(tab: Page) {
	const line = tab.locator("#line");
	await line.tap();
	const screen = tab.viewportSize()!;
	await tab.setViewportSize({ width: screen.width, height: 420 });
	await tab.waitForFunction(() => document.querySelector(".app")!.clientHeight === innerHeight);
	await tab.keyboard.insertText("First line");
	await tab.keyboard.press("Shift+Enter");
	await tab.keyboard.insertText("Second line");
	if (await line.inputValue() !== "First line\nSecond line") fail("touch input lost part of the draft");
	if (
		!await line.evaluate((el) => {
			const box = el.getBoundingClientRect();
			return box.top >= 0 && box.bottom <= innerHeight;
		})
	) fail("the multiline draft left the phone screen");
	await tab.locator("#sendBtn").tap();
	const sent = tab.locator("#log .bubble").filter({ hasText: "Second line" });
	await sent.first().waitFor();
	if (
		await sent.count() !== 1 || await line.inputValue() !== "" || !await line.evaluate((el) => el.matches(":focus"))
	) {
		fail("tapping Send must post once, clear the draft and keep the caret in the composer");
	}
	await line.fill(":s");
	const option = tab.locator("#completePop [role=option]").nth(1);
	await option.waitFor();
	await option.dispatchEvent("pointermove", { pointerType: "touch" });
	if (await option.getAttribute("aria-selected") === "true") fail("touch movement picked a completion");
	const glyph = await option.locator(".complete-glyph").innerText();
	await option.tap();
	if (await line.inputValue() !== glyph) fail("a tap did not accept the touched completion");
	await line.fill("");
	await line.blur();
	await tab.setViewportSize(screen);
	await tab.waitForFunction(() => document.querySelector(".app")!.clientHeight === innerHeight);
}

export async function run(browser: Browser, port: number): Promise<void> {
	const context = await browser.newContext({ viewport: { width: 390, height: 844 }, hasTouch: true, isMobile: true });
	try {
		const tab = await joinAs(browser, port, "thumb", { context });
		if (!await tab.evaluate(() => matchMedia("(pointer: coarse)").matches)) {
			fail("the touch target scene did not present a coarse pointer");
		}
		await sendByTouch(tab);
		const covered = await coveredOnPhone(tab);
		if (covered.length > 0) {
			fail(`a phone page has a touch margin over a neighbor, or slides sideways:\n${covered.join("\n")}`);
		}
	} finally {
		await context.close();
	}
}
