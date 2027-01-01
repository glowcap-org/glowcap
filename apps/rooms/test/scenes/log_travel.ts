// A change to the page moves what it displaces, and the page draws that move.
//
// The moves are started from script, which the stylesheet's rule for a reader
// who asked for less motion does not reach. So this phase watches two readers
// of one room. One sees the rows of the log travel when a line lands, and a
// count roll and a member's row fade in when somebody arrives. The other
// asked for less motion and is started no move, until they ask for motion
// again.
//
// A row on its way to its place can be drawn past the log's end. The reader
// stays at the end through that, and through a line that lands while such a
// row is still on its way. The last part holds both, with every move held at
// its start. A reader who then scrolls a little way up stays there when a line
// lands, and the way back to the latest reaches it while lines still land.
// Back at the end, a draft that grows by lines moves the log up with it, so
// the newest line stays clear of the field.

import type { Browser, Page } from "playwright";
import { describePresence } from "../../lib/text/admission.ts";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { awaitBubble, confirmTitleLeave, say } from "./harness.ts";

const ROOM = "travel";
const THIRD_NAME = "travel-third";
const LINE = "a line that moves the log";
const AGAIN = "a line for a reader who wants motion back";
const SHORT = "a short line first";
const LAST = "a line after both tall ones";
const AFTER = "a line for a reader who scrolled up a little";
const OWN = "a line of my own from further up";
const BELOW = "another line under a reader further up";
const ON_THE_WAY = "a line that lands on the way back";
/** A scroll of about one line of text. */
const A_LITTLE = 20;
/** A line that wraps taller than the room the composer leaves under the log,
 * and well short of a screen. */
export function tall(what: string, parts = 20): string {
	return Array.from({ length: parts }, (_, at) => `part ${at + 1} of ${what} long enough to wrap many times`).join(
		" ",
	);
}
const TALL = tall("a line");
const BEHIND = tall("the line behind it");

type Moves = { rows: number; bubbles: number; rolls: number; members: number; all: number };

/** Count the moves the page starts from script from here on, by what moves,
 * and hold each at its start while the reader's moves are held. */
export async function countMoves(tab: Page): Promise<void> {
	await tab.evaluate(() => {
		const counted = document.documentElement.dataset;
		const count = (name: string) => counted[name] = String(Number(counted[name] ?? 0) + 1);
		const animate = Element.prototype.animate;
		Element.prototype.animate = function (frames, timing) {
			count("proofMoves");
			if (this.parentElement?.id === "log") count("proofRowMoves");
			if (this.matches("[data-chat-line]")) count("proofBubbleFades");
			if (this.parentElement?.id === "members") count("proofMemberMoves");
			if (this.classList.contains("rolling-count")) count("proofRollMoves");
			const move = animate.call(this, frames, timing);
			if (counted.proofHeld === "1") move.pause();
			return move;
		};
	});
}

/** Hold every move this reader is started at its start, or let them all run. */
export async function holdMoves(tab: Page, held: boolean): Promise<void> {
	await tab.evaluate((held) => {
		document.documentElement.dataset.proofHeld = held ? "1" : "0";
		if (held) return;
		for (const move of document.getAnimations()) if (move.playState === "paused") move.play();
	}, held);
}

/** How far a reader is from the log's end, once the page has been told of
 * every scroll so far. */
async function pastEnd(tab: Page, who: string): Promise<number> {
	const past = await tab.evaluate(async () => {
		// A scroll is told to the page before the frame after it is drawn.
		await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
		const region = document.querySelector(".log-scroll");
		// The glide back to the end moves the column's drawing, which counts in
		// scrollHeight, so the column's own height is what says where it ends.
		const column = region?.firstElementChild;
		if (region == null || !(column instanceof HTMLElement)) return null;
		return Math.abs(column.offsetHeight - region.clientHeight - region.scrollTop);
	});
	if (past == null) fail(`${who} has no log to read`);
	return past;
}

async function moves(tab: Page): Promise<Moves> {
	return await tab.evaluate(() => {
		const counted = document.documentElement.dataset;
		return {
			rows: Number(counted.proofRowMoves ?? 0),
			bubbles: Number(counted.proofBubbleFades ?? 0),
			rolls: Number(counted.proofRollMoves ?? 0),
			members: Number(counted.proofMemberMoves ?? 0),
			all: Number(counted.proofMoves ?? 0),
		};
	});
}

/** The reader's member list has this many rows. */
export async function sees(tab: Page, who: string, members: number): Promise<void> {
	await tab.waitForFunction(
		(count) => document.querySelectorAll("#members li").length === count,
		members,
		{ timeout: 30_000 },
	).catch(() => fail(`${who} never saw ${members} members in the room`));
}

/** How far the newest row of the log reaches under the composer, once the
 * page has drawn what it was last told. Above the composer this is negative. */
async function underComposer(tab: Page): Promise<number> {
	const under = await tab.evaluate(async () => {
		await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
		const row = document.querySelector("#log > :last-child");
		const band = document.querySelector(".stream .composer");
		return row == null || band == null
			? null
			: row.getBoundingClientRect().bottom - band.getBoundingClientRect().top;
	});
	if (under == null) fail("travel-moving has no log row or composer to measure");
	return under;
}

/** No row of the log is moving. A move ends where the log put the row, so one
 * still listed long after the last change is holding the row somewhere else. */
export async function rowsAtRest(tab: Page, who: string): Promise<void> {
	await tab.waitForFunction(
		() => [...document.querySelectorAll("#log > *")].every((row) => row.getAnimations().length === 0),
		undefined,
		{ timeout: 10_000 },
	).catch(() => fail(`a row of ${who}'s log was still moving ten seconds after the last change`));
}

async function presenceScroll(
	pinned: Page,
	reading: Page,
	first: Page,
	second: Page,
	secondName: string,
): Promise<void> {
	for (const tab of [pinned, reading]) {
		await tab.setViewportSize({ width: 360, height: 640 });
		await tab.emulateMedia({ reducedMotion: "reduce" });
		await tab.addStyleTag({ content: "#log .sys-line { max-width: 16ch; }" });
	}
	// The session journal timestamps notices with each reader’s wall clock.
	// Keep both departures in one moment while real browser timers keep running.
	const admittedAt = new Date();
	await Promise.all([pinned, reading].map((tab) => tab.clock.setFixedTime(admittedAt)));
	await confirmTitleLeave(first);
	const departure = describePresence([[THIRD_NAME, "left"]]).text;
	const notice = (tab: Page) => tab.locator("#log .sys-line").filter({ hasText: departure });
	for (const tab of [pinned, reading]) await notice(tab).waitFor();
	const mark = (tab: Page) =>
		notice(tab).evaluate((row) => {
			row.setAttribute("data-presence-proof", "");
			return row.getBoundingClientRect().height;
		});
	const before = await mark(pinned);
	await mark(reading);
	await pinned.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, Number.MAX_SAFE_INTEGER));
	await reading.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, 0));
	await pinned.waitForFunction(() => {
		const root = document.querySelector(".log-scroll")!;
		return root.scrollHeight > root.clientHeight && root.scrollHeight - root.clientHeight - root.scrollTop <= 1;
	});
	const readingAt = await reading.evaluate(() => document.querySelector("#log > *")!.getBoundingClientRect().top);

	await confirmTitleLeave(second);
	const updated = "#log .sys-line[data-presence-proof]";
	await pinned.locator(updated).filter({ hasText: secondName }).waitFor({ timeout: 5_000 });
	if (await pinned.locator(updated).getAttribute("aria-atomic") !== "true") {
		fail("the rewritten presence notice must be announced as a whole");
	}
	const after = await pinned.locator(updated).evaluate((row) => row.getBoundingClientRect().height);
	if (after <= before) fail("the presence notice did not wrap when the second member left");
	await pinned.waitForFunction(() => {
		const root = document.querySelector(".log-scroll")!;
		return root.scrollHeight - root.clientHeight - root.scrollTop <= 1;
	});
	await reading.locator(updated).filter({ hasText: secondName }).waitFor({ timeout: 5_000 });
	const stillAt = await reading.evaluate(() => document.querySelector("#log > *")!.getBoundingClientRect().top);
	if (Math.abs(stillAt - readingAt) > 1) {
		fail("a presence notice moved a reader who had scrolled up");
	}
}

export async function run(browser: Browser, port: number): Promise<void> {
	const moving = await joinAs(browser, port, "travel-moving", { room: ROOM });
	const calm = await joinAs(browser, port, "travel-calm", { room: ROOM });
	const tabs = [moving, calm];
	try {
		await calm.emulateMedia({ reducedMotion: "reduce" });
		await sees(moving, "travel-moving", 2);
		await sees(calm, "travel-calm", 2);
		await countMoves(moving);
		await countMoves(calm);

		const before = await moves(moving);
		await say(moving, LINE);
		await awaitBubble(moving, LINE, "travel-moving");
		await awaitBubble(calm, LINE, "travel-calm");
		const line = await moves(moving);
		if (line.rows === before.rows) fail(`a line landed and no row of the log traveled: ${JSON.stringify(line)}`);
		if (line.bubbles !== before.bubbles + 1) {
			fail(`exactly the new bubble should fade: ${JSON.stringify({ before, line })}`);
		}

		const third = await joinAs(browser, port, THIRD_NAME, { room: ROOM });
		tabs.push(third);
		await sees(moving, "travel-moving", 3);
		await sees(calm, "travel-calm", 3);
		const arrival = await moves(moving);
		if (arrival.members === line.members) {
			fail(`a member arrived and their row did not: ${JSON.stringify(arrival)}`);
		}
		if (arrival.rolls === line.rolls) fail(`a member arrived and no count rolled: ${JSON.stringify(arrival)}`);

		const spared = await moves(calm);
		if (spared.all !== 0) {
			fail(`a reader who asked for less motion was started moves from script: ${JSON.stringify(spared)}`);
		}
		// The same reader, wanting motion again, is started moves. So it was
		// the asking that spared them and nothing else about that tab.
		await calm.emulateMedia({ reducedMotion: "no-preference" });
		await say(moving, AGAIN);
		await awaitBubble(calm, AGAIN, "travel-calm");
		const wanted = await moves(calm);
		if (wanted.rows === 0) fail(`a reader who wants motion again was started none: ${JSON.stringify(wanted)}`);

		// A tall line joins its author's group, so the group starts its move
		// drawn past the log's end. The move is held there while a second tall
		// line lands. The reader is at the end through both.
		await say(calm, SHORT);
		await awaitBubble(moving, SHORT, "travel-moving");
		await rowsAtRest(moving, "travel-moving");
		await holdMoves(moving, true);
		await say(calm, TALL);
		await awaitBubble(moving, TALL, "travel-moving");
		const first = await pastEnd(moving, "travel-moving");
		if (first > 1) fail(`a tall line on its way left its reader ${first}px from the end`);
		// The line is still held where its move began, or the next one would
		// land behind nothing.
		const held = await moving.evaluate(() =>
			[...document.querySelectorAll("#log > *")].filter((row) =>
				row.getAnimations().some((move) => move.playState === "paused")
			).length
		);
		if (held === 0) fail("a tall line landed with no row on its way");
		await say(third, BEHIND);
		await awaitBubble(moving, BEHIND, "travel-moving");
		const second = await pastEnd(moving, "travel-moving");
		if (second > 1) fail(`a line behind one still on its way left its reader ${second}px from the end`);
		await holdMoves(moving, false);
		await rowsAtRest(moving, "travel-moving");
		await say(calm, LAST);
		await awaitBubble(moving, LAST, "travel-moving");
		await rowsAtRest(moving, "travel-moving");
		const short = await pastEnd(moving, "travel-moving");
		if (short > 1) {
			fail(`a reader at the end of the log was left ${short}px short of it after two tall lines and the next`);
		}

		// A reader who scrolls a little way up has left the end, though still
		// near it, and a line that lands leaves them where they scrolled to.
		const place = () =>
			moving.evaluate(async () => {
				await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
				return document.querySelector("#log > *")!.getBoundingClientRect().top;
			});
		await moving.evaluate((by) => document.querySelector(".log-scroll")!.scrollBy(0, -by), A_LITTLE);
		const left = await place();
		await say(calm, AFTER);
		await awaitBubble(moving, AFTER, "travel-moving");
		await rowsAtRest(moving, "travel-moving");
		const stayed = await place();
		if (Math.abs(stayed - left) > 1) {
			fail(`a reader who scrolled ${A_LITTLE}px up was moved from ${left} to ${stayed} by a line landing`);
		}

		// A line of the reader's own is always shown to them, so posting it from
		// further up brings them to the end.
		await say(moving, OWN);
		await awaitBubble(moving, OWN, "travel-moving");
		const own = await pastEnd(moving, "travel-moving");
		if (own > 1) fail(`a reader who posted from further up was left ${own}px from their own line`);
		await rowsAtRest(moving, "travel-moving");
		await moving.evaluate((by) => document.querySelector(".log-scroll")!.scrollBy(0, -by), A_LITTLE);
		await place();
		await say(calm, BELOW);
		await awaitBubble(moving, BELOW, "travel-moving");

		// The way back is the end at once, so a line that lands on the way
		// there leaves the reader at it.
		await moving.locator("#jump").click();
		await say(calm, ON_THE_WAY);
		await awaitBubble(moving, ON_THE_WAY, "travel-moving");
		const back = await pastEnd(moving, "travel-moving");
		if (back > 1) fail(`the way back to the latest stopped ${back}px short of it`);
		await rowsAtRest(moving, "travel-moving");
		// The glide back draws the whole column on its way to the end.
		await moving.waitForFunction(() => document.querySelector("#log")!.getAnimations().length === 0);
		await moving.locator("#line").click();
		for (let lines = 0; lines <= 6; lines++) {
			if (lines > 0) await moving.keyboard.press("Shift+Enter");
			await moving.keyboard.type(`draft line ${lines + 1}`);
			const under = await underComposer(moving);
			if (under > 1) fail(`with a draft ${lines + 1} lines long, the newest line sat ${under}px under the field`);
		}
		await moving.fill("#line", "");

		const fourthName = "travel-fourth-with-a-long-name";
		const fourth = await joinAs(browser, port, fourthName, { room: ROOM });
		tabs.push(fourth);
		await say(third, "starting the next presence moment");
		await awaitBubble(moving, "starting the next presence moment", "travel-moving");
		await awaitBubble(calm, "starting the next presence moment", "travel-calm");
		await presenceScroll(moving, calm, third, fourth, fourthName);
	} finally {
		for (const tab of tabs) await tab.context().close();
	}
}
