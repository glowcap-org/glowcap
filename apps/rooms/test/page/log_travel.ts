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
// its start so that the second line lands while the first is as far out as it
// gets. A reader who then scrolls a little way up stays there when a line
// lands. Back at the end, a draft that grows by lines moves the log up with
// it, so the newest line stays clear of the field.
//
// On a phone the page is the scroll region, and a layer drawn over it must not
// have the page scrolled under it. The last scene covers the page with
// Settings, the members sheet and the room list while lines land, and shows
// other conversations under them. The page stays where it was. When the layer
// goes, the conversation that was on show ends at its foot with its rows
// traveling there, and one shown under the layer or opened from the list is
// placed with no travel. A conversation the reader had left away from its end
// comes back where they left it, and so does a scroll made as the layer rose.
// A phone turned upright under Settings still follows its end, and a reader
// on an earlier line stays on that line each way the phone turns, under
// Settings too.

import type { Browser, Page } from "playwright";
import { describePresence } from "../../lib/text/admission.ts";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { TRAVEL } from "../../web/ui/motion.ts";
import { NEAR_END } from "../../web/ui/panes/log_travel.tsx";
import { awaitBubble, confirmTitleLeave, openDmTo, say } from "./harness.ts";

const ROOM = "travel";
const THIRD_NAME = "travel-third";
const LINE = "a line that moves the log";
const AGAIN = "a line for a reader who wants motion back";
const SHORT = "a short line first";
const LAST = "a line after both tall ones";
const AFTER = "a line for a reader who scrolled up a little";
/** A line that wraps taller than the room the composer leaves under the log,
 * and well short of a screen. */
function tall(what: string, parts = 20): string {
	return Array.from({ length: parts }, (_, at) => `part ${at + 1} of ${what} long enough to wrap many times`).join(
		" ",
	);
}
const TALL = tall("a line");
const BEHIND = tall("the line behind it");

type Moves = { rows: number; bubbles: number; rolls: number; members: number; all: number };

/** Count the moves the page starts from script from here on, by what moves,
 * and hold each at its start while the reader's moves are held. */
async function countMoves(tab: Page): Promise<void> {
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
async function holdMoves(tab: Page, held: boolean): Promise<void> {
	await tab.evaluate((held) => {
		document.documentElement.dataset.proofHeld = held ? "1" : "0";
		if (held) return;
		for (const move of document.getAnimations()) if (move.playState === "paused") move.play();
	}, held);
}

/** How far the log's region reports itself past where its reader is, once the page has
 * been told of every scroll so far. A reader at the end is at no distance from
 * it, so this is how far rows in motion are drawn past the end. */
async function pastEnd(tab: Page, who: string): Promise<number> {
	const past = await tab.evaluate(async () => {
		// A scroll is told to the page before the frame after it is drawn.
		await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
		const region = document.querySelector(".log-scroll");
		return region == null ? null : region.scrollHeight - region.scrollTop - region.clientHeight;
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
async function sees(tab: Page, who: string, members: number): Promise<void> {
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
async function rowsAtRest(tab: Page, who: string): Promise<void> {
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
	await pinned.evaluate(() => globalThis.scrollTo(0, document.documentElement.scrollHeight));
	await reading.evaluate(() => globalThis.scrollTo(0, 0));
	await pinned.waitForFunction(() => {
		const root = document.documentElement;
		return root.scrollHeight > root.clientHeight && root.scrollHeight - scrollY - root.clientHeight <= 1;
	});
	await reading.waitForFunction(() => scrollY === 0);

	await confirmTitleLeave(second);
	const updated = "#log .sys-line[data-presence-proof]";
	await pinned.locator(updated).filter({ hasText: secondName }).waitFor({ timeout: 5_000 });
	if (await pinned.locator(updated).getAttribute("aria-atomic") !== "true") {
		fail("the rewritten presence notice must be announced as a whole");
	}
	const after = await pinned.locator(updated).evaluate((row) => row.getBoundingClientRect().height);
	if (after <= before) fail("the presence notice did not wrap when the second member left");
	await pinned.waitForFunction(() => {
		const root = document.documentElement;
		return root.scrollHeight - scrollY - root.clientHeight <= 1;
	});
	await reading.locator(updated).filter({ hasText: secondName }).waitFor({ timeout: 5_000 });
	if (await reading.evaluate(() => scrollY) !== 0) fail("a presence notice moved a reader who had scrolled up");
}

const PHONE_ROOM = "travel-phone";
const READER = "phone-reader";
const TALKER = "phone-talker";

/** How far the page's end is below what the phone shows. */
function footGap(tab: Page): Promise<number> {
	return tab.evaluate(() => {
		const root = document.documentElement;
		return root.scrollHeight - scrollY - root.clientHeight;
	});
}

/** The page ends at its foot, with no row still on its way to its place. */
async function atFoot(tab: Page, who: string): Promise<void> {
	await rowsAtRest(tab, who);
	await tab.waitForFunction(
		() => {
			const root = document.documentElement;
			return root.scrollHeight > root.clientHeight && root.scrollHeight - scrollY - root.clientHeight <= 1;
		},
		undefined,
		{ timeout: 10_000 },
	).catch(async () => fail(`${who}'s page ended ${await footGap(tab)}px short of its foot`));
}

/** Close Settings and wait until it has gone. */
async function closeSheet(tab: Page): Promise<void> {
	await tab.keyboard.press("Escape");
	await tab.locator("#settingsTitle").waitFor({ state: "hidden" });
}

/** Two frames on. The page hears of a scroll a frame after it, and that is
 * when it records where the conversation was left. */
function twoFrames(tab: Page): Promise<void> {
	return tab.evaluate(() =>
		new Promise<void>((drawn) => requestAnimationFrame(() => requestAnimationFrame(() => drawn())))
	);
}

/** From the direct line: the room at its foot, Settings over it, and the
 * direct line shown under the sheet. */
async function directUnderSheet(phone: Page): Promise<void> {
	await phone.evaluate((room) => {
		const rows = [...document.querySelectorAll<HTMLElement>("#roomList .room-open")];
		rows.find((row) => row.querySelector(".rname-text")?.textContent === room)?.click();
	}, PHONE_ROOM);
	await phone.waitForFunction(
		(name) => document.getElementById("roomName")?.textContent?.trim() === name,
		PHONE_ROOM,
		{ timeout: 30_000 },
	);
	await phone.evaluate(() => globalThis.scrollTo(0, document.documentElement.scrollHeight));
	await atFoot(phone, READER);
	await phone.click("#settingsBtn");
	await phone.locator("#settingsTitle").waitFor();
	await phone.evaluate(() => document.querySelector<HTMLElement>("#dmList .dm-open")?.click());
	await phone.waitForFunction(
		(name) => document.getElementById("roomName")?.textContent?.trim() === name,
		TALKER,
		{ timeout: 30_000 },
	);
}

/** The rows of the log that carry a move by a distance, with how far and how it is timed. */
function rowTravels(tab: Page): Promise<{ by: number; duration: number; easing: string }[]> {
	return tab.evaluate(() =>
		[...document.querySelectorAll("#log > *")].flatMap((row) =>
			row.getAnimations().flatMap((move) => {
				const timing = move.effect?.getTiming();
				const frames = move.effect instanceof KeyframeEffect ? move.effect.getKeyframes() : [];
				const by = frames.map((frame) =>
					Number(/translateY\((-?[\d.]+)px\)/.exec(String(frame.transform))?.[1] ?? 0)
				)
					.find((px) => px !== 0);
				return by != null && timing != null
					? [{ by, duration: Number(timing.duration), easing: String(timing.easing) }]
					: [];
			})
		)
	);
}

/** A phone covered by a sheet is not scrolled under it, and ends at its foot,
 * the rows traveling there, when the sheet goes. */
async function phoneUnderSheet(browser: Browser, port: number): Promise<void> {
	const phone = await joinAs(browser, port, READER, { room: PHONE_ROOM, viewport: { width: 360, height: 640 } });
	const talker = await joinAs(browser, port, TALKER, { room: PHONE_ROOM });
	try {
		await sees(phone, READER, 2);
		await sees(talker, TALKER, 2);
		await countMoves(phone);
		for (const at of [1, 2]) {
			await say(talker, tall(`phone line ${at}`));
			await awaitBubble(phone, `phone line ${at}`, READER);
		}
		await phone.evaluate(() => globalThis.scrollTo(0, document.documentElement.scrollHeight));
		await atFoot(phone, READER);

		// Lines land under the sheet and the page is not written.
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		const covered = await phone.evaluate(() => ({ top: scrollY, height: document.documentElement.scrollHeight }));
		// Short lines, so the page's end is less than a screen from where the
		// reader stood and the rows near them can travel there.
		for (const at of [1, 2, 3]) {
			await say(talker, `covered line ${at}`);
			await awaitBubble(phone, `covered line ${at}`, READER);
		}
		await twoFrames(phone);
		const under = await phone.evaluate(() => ({ top: scrollY, height: document.documentElement.scrollHeight }));
		if (under.height <= covered.height) {
			fail(`no line landed under the sheet: ${JSON.stringify({ covered, under })}`);
		}
		if (under.top !== covered.top) {
			fail(`the page was scrolled from ${covered.top} to ${under.top} under the sheet`);
		}

		// The sheet goes: the page ends at its foot and its rows travel there.
		await holdMoves(phone, true);
		await closeSheet(phone);
		await phone.waitForFunction(
			() =>
				[...document.querySelectorAll("#log > *")].some((row) =>
					row.getAnimations().some((move) =>
						move.effect instanceof KeyframeEffect &&
						move.effect.getKeyframes().some((frame) =>
							typeof frame.transform === "string" && /translateY\((?!0px)/.test(frame.transform)
						)
					)
				),
			undefined,
			{ timeout: 10_000 },
		).catch(() => fail("the page jumped to its end with no row traveling when the sheet went"));
		const travels = await rowTravels(phone);
		if (
			travels.some((move) => move.duration <= TRAVEL.duration || move.easing !== "cubic-bezier(0.3, 0, 0.2, 1)")
		) {
			fail(`a page that moved a long way did not pace its travel: ${JSON.stringify(travels)}`);
		}
		await holdMoves(phone, false);
		await atFoot(phone, READER);

		// The members sheet covers the page as a dialog does.
		await phone.click("#membersToggle");
		await phone.waitForSelector(".app.members-open");
		const sheeted = await phone.evaluate(() => scrollY);
		await say(talker, tall("a line under the members"));
		await awaitBubble(phone, "a line under the members", READER);
		await twoFrames(phone);
		const moved = await phone.evaluate(() => scrollY);
		if (moved !== sheeted) fail(`the page was scrolled from ${sheeted} to ${moved} under the members sheet`);
		await phone.keyboard.press("Escape");
		await phone.waitForSelector(".app:not(.members-open)");
		await atFoot(phone, READER);

		// A reader who scrolls away and raises the sheet before the page has
		// heard of the scroll keeps that place when a line lands under it.
		await phone.evaluate(() => {
			globalThis.scrollTo(0, 0);
			document.getElementById("membersToggle")?.click();
		});
		await phone.waitForSelector(".app.members-open");
		await say(talker, tall("a line after the scroll"));
		await awaitBubble(phone, "a line after the scroll", READER);
		await phone.keyboard.press("Escape");
		await phone.waitForSelector(".app:not(.members-open)");
		await rowsAtRest(phone, READER);
		const kept = await phone.evaluate(() => scrollY);
		if (kept !== 0) fail(`a reader who scrolled to the top and raised the members sheet came back ${kept}px down`);

		// A conversation shown under the sheet ends at its own foot, though the
		// reader had left the end of the one before it.
		await openDmTo(talker, READER);
		// Short enough that its foot is within a glide of its top.
		await say(talker, tall("direct line", 10));
		await phone.waitForSelector("#dmList .dm-open", { state: "attached", timeout: 30_000 });
		await phone.evaluate(() => globalThis.scrollTo(0, 0));
		await phone.waitForFunction(() => scrollY === 0);
		if ((await phone.textContent("#roomName"))?.trim() === TALKER) fail("the direct line opened by itself");
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		await phone.evaluate(() => document.querySelector<HTMLElement>("#dmList .dm-open")?.click());
		await phone.waitForFunction(
			(name) => document.getElementById("roomName")?.textContent?.trim() === name,
			TALKER,
			{ timeout: 30_000 },
		);
		await awaitBubble(phone, "direct line", READER);
		if (await phone.evaluate(() => scrollY) !== 0) fail("showing a conversation under the sheet scrolled the page");
		// The reader first sees it where it ends, so none of its rows travel
		// once the moves of its own arrival have ended.
		await rowsAtRest(phone, READER);
		await holdMoves(phone, true);
		await closeSheet(phone);
		await twoFrames(phone);
		const arrived = await rowTravels(phone);
		if (arrived.length > 0) {
			fail(`a conversation first shown under the sheet traveled into place: ${JSON.stringify(arrived)}`);
		}
		const placed = await phone.evaluate(() => ({ by: scrollY, screen: innerHeight }));
		if (placed.by <= 0 || placed.by >= placed.screen / 2) {
			fail(
				`the direct line was placed ${placed.by}px on, which is not within a glide on a ${placed.screen}px screen`,
			);
		}
		await holdMoves(phone, false);
		await atFoot(phone, READER);
		const newest = await phone.evaluate(() => {
			const row = document.querySelector("#log > :last-child")?.getBoundingClientRect();
			return row == null ? null : { top: row.top, bottom: row.bottom, view: innerHeight };
		});
		if (newest == null || newest.bottom > newest.view + 1 || newest.bottom <= 0) {
			fail(`the conversation shown under the sheet did not show its end: ${JSON.stringify(newest)}`);
		}

		// A conversation the reader left at its end follows a line that lands
		// in it under the sheet.
		await twoFrames(phone);
		await directUnderSheet(phone);
		await say(talker, tall("a second direct line"));
		await awaitBubble(phone, "a second direct line", READER);
		await closeSheet(phone);
		await atFoot(phone, READER);

		// A conversation the reader left away from its end keeps that place
		// when it is shown under the sheet and a line lands in it, though the
		// reader was at the end of the one before it.
		await phone.evaluate(() => globalThis.scrollTo(0, 0));
		await phone.waitForFunction(() => scrollY === 0);
		await twoFrames(phone);
		await directUnderSheet(phone);
		await say(talker, "a third direct line");
		await awaitBubble(phone, "a third direct line", READER);
		await closeSheet(phone);
		await rowsAtRest(phone, READER);
		await phone.waitForFunction(() => scrollY === 0, undefined, { timeout: 10_000 }).catch(async () =>
			fail(
				`a conversation left at its top came back ${await phone.evaluate(() =>
					scrollY
				)}px down a page that scrolls ${await phone
					.evaluate(() => document.documentElement.scrollHeight - innerHeight)}px`,
			)
		);

		// The room list covers the page as a sheet does. A room opened from it
		// arrives as the list goes, so none of its rows travel from where the
		// conversation before it left the page. The room is left a short glide
		// from that place, so a row that did travel would show.
		await phone.evaluate(() => globalThis.scrollTo(0, document.documentElement.scrollHeight));
		await atFoot(phone, READER);
		await twoFrames(phone);
		const foot = await phone.evaluate(() => scrollY);
		const left = foot + 300;
		await phone.evaluate((room) => {
			const rows = [...document.querySelectorAll<HTMLElement>("#roomList .room-open")];
			rows.find((row) => row.querySelector(".rname-text")?.textContent === room)?.click();
		}, PHONE_ROOM);
		await phone.waitForFunction(
			(name) => document.getElementById("roomName")?.textContent?.trim() === name,
			PHONE_ROOM,
			{ timeout: 30_000 },
		);
		await phone.evaluate((top) => globalThis.scrollTo(0, top), left);
		await phone.waitForFunction((top) => scrollY === top, left, { timeout: 10_000 }).catch(() =>
			fail(`the room is too short to be left ${left}px down`)
		);
		await twoFrames(phone);
		await phone.evaluate(() => document.querySelector<HTMLElement>("#dmList .dm-open")?.click());
		await phone.waitForFunction(
			(name) => document.getElementById("roomName")?.textContent?.trim() === name,
			TALKER,
			{ timeout: 30_000 },
		);
		await atFoot(phone, READER);
		await twoFrames(phone);
		await phone.click("#roomsRailToggle");
		await phone.waitForSelector(".app.show-list");
		const listed = await phone.evaluate(() => scrollY);
		await say(talker, tall("a line under the list"));
		await awaitBubble(phone, "a line under the list", READER);
		await twoFrames(phone);
		const underList = await phone.evaluate(() => scrollY);
		if (underList !== listed) fail(`the page was scrolled from ${listed} to ${underList} under the room list`);
		await rowsAtRest(phone, READER);
		await holdMoves(phone, true);
		await phone.locator("#roomList .room-open").filter({ hasText: PHONE_ROOM }).click();
		await phone.waitForFunction(
			(name) => document.getElementById("roomName")?.textContent?.trim() === name,
			PHONE_ROOM,
			{ timeout: 30_000 },
		);
		await twoFrames(phone);
		const opened = await rowTravels(phone);
		if (opened.length > 0) fail(`a room opened from the list traveled into place: ${JSON.stringify(opened)}`);
		await holdMoves(phone, false);
		const back = await phone.evaluate(() => scrollY);
		if (Math.abs(back - left) > 1) fail(`a room left ${left}px down came back at ${back}px from the list`);

		// A phone turned on its side has room for the wide layout, where the
		// conversation scrolls in a region of its own. A reader at the end is
		// at the end of whichever region scrolls, and turning the phone
		// upright under Settings is no scroll of theirs.
		await phone.evaluate(() => globalThis.scrollTo(0, document.documentElement.scrollHeight));
		await atFoot(phone, READER);
		await twoFrames(phone);
		await phone.setViewportSize({ width: 900, height: 414 });
		await phone.waitForFunction(
			() => {
				const region = document.querySelector(".log-scroll");
				return region != null && region.scrollHeight > region.clientHeight &&
					region.scrollHeight - region.scrollTop - region.clientHeight <= 2;
			},
			undefined,
			{ timeout: 10_000 },
		).catch(() => fail("a reader at the end did not stay there when the phone was turned on its side"));
		await twoFrames(phone);
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		await phone.setViewportSize({ width: 360, height: 640 });
		await phone.waitForFunction(() =>
			document.documentElement.scrollHeight > document.documentElement.clientHeight
		);
		await twoFrames(phone);
		await closeSheet(phone);
		await atFoot(phone, READER);

		// A reader on an earlier line is on that line in whichever region
		// scrolls, though the lines wrap anew at each width: the same share
		// of the same line is above what they see.
		await phone.evaluate(() => globalThis.scrollTo(0, Math.round(document.documentElement.scrollHeight / 3)));
		await twoFrames(phone);
		const reads = () => {
			const log = document.querySelector("#log");
			if (log == null || log.parentElement == null) return null;
			const top = Math.max(log.parentElement.getBoundingClientRect().top, 0);
			const line = [...log.querySelectorAll("[data-chat-line]")]
				.find((each) => each.getBoundingClientRect().bottom >= top + 1);
			if (line == null) return null;
			const box = line.getBoundingClientRect();
			return { line: line.getAttribute("data-chat-line"), above: Math.max(0, top - box.top) / box.height };
		};
		const read = await phone.evaluate(reads);
		if (read == null || read.line == null) fail("the reader is on no line a third of the way down the room");
		const last = await phone.evaluate(() =>
			[...document.querySelectorAll("#log [data-chat-line]")].at(-1)?.getAttribute("data-chat-line")
		);
		if (read.line === last) fail("the reader a third of the way down the room is on its last line");
		const stays = (wide: boolean, turned: string) =>
			phone.waitForFunction(
				({ line, above, wide }) => {
					const log = document.querySelector("#log");
					const region = document.querySelector(".log-scroll");
					if (log == null || log.parentElement == null || region == null) return false;
					if ((region.scrollHeight > region.clientHeight) !== wide) return false;
					const top = Math.max(log.parentElement.getBoundingClientRect().top, 0);
					const box = [...log.querySelectorAll("[data-chat-line]")]
						.find((each) => each.getAttribute("data-chat-line") === line)?.getBoundingClientRect();
					return box != null && Math.abs(box.top + above * box.height - top) <= 2;
				},
				{ ...read, wide },
				{ timeout: 10_000 },
			).catch(async () =>
				fail(
					`a reader ${Math.round(read.above * 100)}% into line ${read.line} was at ${
						JSON.stringify(await phone.evaluate(reads))
					} with the phone turned ${turned}`,
				)
			);
		for (
			const [size, turned] of [
				[{ width: 900, height: 414 }, "on its side"],
				[{ width: 360, height: 640 }, "upright"],
				[{ width: 900, height: 414 }, "on its side again"],
			] as const
		) {
			await phone.setViewportSize(size);
			await stays(size.width > 820, turned);
			await twoFrames(phone);
		}
		// Turned upright under Settings the page is not written until the
		// sheet goes, and the reader is on their line then.
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		await phone.setViewportSize({ width: 360, height: 640 });
		await phone.waitForFunction(() =>
			document.documentElement.scrollHeight > document.documentElement.clientHeight
		);
		await twoFrames(phone);
		await closeSheet(phone);
		await stays(false, "upright under Settings");
	} finally {
		for (const tab of [phone, talker]) await tab.context().close();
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

		// A tall line joins its author's group, so the group grows by more than
		// the room under the log and starts its move drawn past the log's end.
		// The move is held there while a second tall line lands. A reader the
		// page kept at the end is as far from the log's reported end after
		// the second line as after the first, because the one group is still
		// drawn where it was.
		await say(calm, SHORT);
		await awaitBubble(moving, SHORT, "travel-moving");
		await rowsAtRest(moving, "travel-moving");
		await holdMoves(moving, true);
		await say(calm, TALL);
		await awaitBubble(moving, TALL, "travel-moving");
		const first = await pastEnd(moving, "travel-moving");
		if (first <= NEAR_END) {
			fail(`the tall line drew its group ${first}px past the log's end, too little to hold anything`);
		}
		await say(third, BEHIND);
		await awaitBubble(moving, BEHIND, "travel-moving");
		const second = await pastEnd(moving, "travel-moving");
		if (Math.abs(second - first) > 2) {
			fail(
				`a line that landed behind a group drawn ${first}px past the log's end left its reader ${second}px from the end the log reports`,
			);
		}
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
		const left = await moving.evaluate(async (by) => {
			const region = document.querySelector(".log-scroll");
			if (region == null) return null;
			region.scrollTop -= by;
			await new Promise((drawn) => requestAnimationFrame(() => requestAnimationFrame(drawn)));
			return region.scrollTop;
		}, NEAR_END / 4);
		if (left == null) fail("travel-moving has no log to scroll");
		await say(calm, AFTER);
		await awaitBubble(moving, AFTER, "travel-moving");
		await rowsAtRest(moving, "travel-moving");
		const stayed = await moving.evaluate(() => document.querySelector(".log-scroll")?.scrollTop ?? null);
		if (stayed == null || Math.abs(stayed - left) > 1) {
			fail(
				`a reader who scrolled ${
					NEAR_END / 4
				}px up from the end was moved from ${left} to ${stayed} by a line landing`,
			);
		}

		await moving.evaluate(() => {
			const region = document.querySelector(".log-scroll");
			if (region != null) region.scrollTop = region.scrollHeight;
		});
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
	await phoneUnderSheet(browser, port);
}
