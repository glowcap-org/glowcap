// A covered conversation holds its position as lines arrive. When the cover
// lifts, follow the latest line only for a reader who was already at the end.
// Turning the phone should preserve the line being read even under Settings.

import type { Browser, Page } from "playwright";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { TRAVEL } from "../../web/ui/motion.ts";
import { awaitBubble, openDmTo, say } from "./harness.ts";
import { countMoves, holdMoves, rowsAtRest, sees, tall } from "./log_travel.ts";

/** A curve that starts with no speed, as a far move's does, in the form the
 * browser reports it. */
const GENTLE_START = /^cubic-bezier\([^,]+, 0,/;

const PHONE_ROOM = "travel-phone";
const READER = "phone-reader";
const TALKER = "phone-talker";

/** How far the page's end is below what the phone shows. */
function footGap(tab: Page): Promise<number> {
	return tab.evaluate(() => {
		const root = document.querySelector(".log-scroll")!;
		return root.scrollHeight - root.scrollTop - root.clientHeight;
	});
}

/** The page ends at its foot, with no row still on its way to its place. */
async function atFoot(tab: Page, who: string): Promise<void> {
	await rowsAtRest(tab, who);
	await tab.waitForFunction(
		() => {
			const root = document.querySelector(".log-scroll")!;
			return root.scrollHeight > root.clientHeight && root.scrollHeight - root.scrollTop - root.clientHeight <= 1;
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

/** Wait until the conversation on show is the one named `name`. */
async function shows(tab: Page, name: string): Promise<void> {
	await tab.waitForFunction(
		(name) => document.getElementById("roomName")?.textContent?.trim() === name,
		name,
		{ timeout: 30_000 },
	);
}

/** Open the phone's room from the list. The click is the page's own, so it
 * lands on a row a layer covers. */
async function showRoom(tab: Page): Promise<void> {
	await tab.evaluate((room) => {
		const rows = [...document.querySelectorAll<HTMLElement>("#roomList .room-open")];
		rows.find((row) => row.querySelector(".rname-text")?.textContent === room)?.click();
	}, PHONE_ROOM);
	await shows(tab, PHONE_ROOM);
}

/** Open the direct line from the list, the same way. */
async function showDirect(tab: Page): Promise<void> {
	await tab.evaluate(() => document.querySelector<HTMLElement>("#dmList .dm-open")?.click());
	await shows(tab, TALKER);
}

/** From the direct line: the room at its foot, Settings over it, and the
 * direct line shown under the sheet. */
async function directUnderSheet(phone: Page): Promise<void> {
	await showRoom(phone);
	await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, Number.MAX_SAFE_INTEGER));
	await atFoot(phone, READER);
	await phone.click("#settingsBtn");
	await phone.locator("#settingsTitle").waitFor();
	await showDirect(phone);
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
export async function run(browser: Browser, port: number): Promise<void> {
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
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, Number.MAX_SAFE_INTEGER));
		await atFoot(phone, READER);

		// Lines land under the sheet and the page is not written.
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		const covered = await phone.evaluate(() => ({
			top: document.querySelector(".log-scroll")!.scrollTop,
			height: document.querySelector(".log-scroll")!.scrollHeight,
		}));
		// Short lines, so the page's end is less than a screen from where the
		// reader stood and the rows near them can travel there.
		for (const at of [1, 2, 3]) {
			await say(talker, `covered line ${at}`);
			await awaitBubble(phone, `covered line ${at}`, READER);
		}
		await twoFrames(phone);
		const under = await phone.evaluate(() => ({
			top: document.querySelector(".log-scroll")!.scrollTop,
			height: document.querySelector(".log-scroll")!.scrollHeight,
		}));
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
			travels.some((move) => move.duration <= TRAVEL.duration || !GENTLE_START.test(move.easing))
		) {
			fail(`a page that moved a long way did not pace its travel: ${JSON.stringify(travels)}`);
		}
		await holdMoves(phone, false);
		await atFoot(phone, READER);

		// The members sheet covers the page as a dialog does.
		await phone.click("#membersToggle");
		await phone.waitForSelector(".app.members-open");
		const sheeted = await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
		await say(talker, tall("a line under the members"));
		await awaitBubble(phone, "a line under the members", READER);
		await twoFrames(phone);
		const moved = await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
		if (moved !== sheeted) fail(`the page was scrolled from ${sheeted} to ${moved} under the members sheet`);
		await phone.keyboard.press("Escape");
		await phone.waitForSelector(".app:not(.members-open)");
		await atFoot(phone, READER);

		// A reader who scrolls away and raises the sheet before the page has
		// heard of the scroll keeps that place when a line lands under it.
		await phone.evaluate(() => {
			document.querySelector(".log-scroll")!.scrollTo(0, 0);
			document.getElementById("membersToggle")?.click();
		});
		await phone.waitForSelector(".app.members-open");
		await say(talker, tall("a line after the scroll"));
		await awaitBubble(phone, "a line after the scroll", READER);
		await phone.keyboard.press("Escape");
		await phone.waitForSelector(".app:not(.members-open)");
		await rowsAtRest(phone, READER);
		const kept = await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
		if (kept !== 0) fail(`a reader who scrolled to the top and raised the members sheet came back ${kept}px down`);

		// A conversation shown under the sheet ends at its own foot, though the
		// reader had left the end of the one before it.
		await openDmTo(talker, READER);
		// Short enough that its foot is within a glide of its top.
		await say(talker, tall("direct line", 10));
		await phone.waitForSelector("#dmList .dm-open", { state: "attached", timeout: 30_000 });
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, 0));
		await phone.waitForFunction(() => document.querySelector(".log-scroll")!.scrollTop === 0);
		if ((await phone.textContent("#roomName"))?.trim() === TALKER) fail("the direct line opened by itself");
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		await showDirect(phone);
		await awaitBubble(phone, "direct line", READER);
		if (await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop) !== 0) {
			fail("showing a conversation under the sheet scrolled the page");
		}
		// The reader first sees it where it ends, so none of its rows travel
		// once the moves of its own arrival have ended.
		await rowsAtRest(phone, READER);
		await holdMoves(phone, true);
		await closeSheet(phone);
		// The page is written to the conversation's foot in the pass that would
		// start a travel, so a row on its way is on show once the page has moved.
		await phone.waitForFunction(() => document.querySelector(".log-scroll")!.scrollTop > 0, undefined, {
			timeout: 10_000,
		}).catch(() => fail("the page stayed at its top when the sheet over a conversation first shown under it went"));
		const arrived = await rowTravels(phone);
		if (arrived.length > 0) {
			fail(`a conversation first shown under the sheet traveled into place: ${JSON.stringify(arrived)}`);
		}
		const placed = await phone.evaluate(() => ({
			by: document.querySelector(".log-scroll")!.scrollTop,
			screen: innerHeight,
		}));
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
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, 0));
		await phone.waitForFunction(() => document.querySelector(".log-scroll")!.scrollTop === 0);
		await twoFrames(phone);
		await directUnderSheet(phone);
		await say(talker, "a third direct line");
		await awaitBubble(phone, "a third direct line", READER);
		await closeSheet(phone);
		await rowsAtRest(phone, READER);
		await phone.waitForFunction(() => document.querySelector(".log-scroll")!.scrollTop === 0, undefined, {
			timeout: 10_000,
		}).catch(async () =>
			fail(
				`a conversation left at its top came back ${await phone.evaluate(() =>
					document.querySelector(".log-scroll")!.scrollTop
				)}px down a page that scrolls ${await phone
					.evaluate(() =>
						document.querySelector(".log-scroll")!.scrollHeight -
						document.querySelector(".log-scroll")!.clientHeight
					)}px`,
			)
		);

		// The room list covers the page as a sheet does. A room opened from it
		// arrives as the list goes, so none of its rows travel from where the
		// conversation before it left the page. The room is left a short glide
		// from that place, so a row that did travel would show.
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, Number.MAX_SAFE_INTEGER));
		await atFoot(phone, READER);
		await twoFrames(phone);
		const foot = await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
		const left = foot + 300;
		await showRoom(phone);
		await phone.evaluate((top) => document.querySelector(".log-scroll")!.scrollTo(0, top), left);
		await phone.waitForFunction((top) => document.querySelector(".log-scroll")!.scrollTop === top, left, {
			timeout: 10_000,
		}).catch(() => fail(`the room is too short to be left ${left}px down`));
		await twoFrames(phone);
		await showDirect(phone);
		await atFoot(phone, READER);
		await twoFrames(phone);
		await phone.click("#roomsRailToggle");
		await phone.waitForSelector(".app.show-list");
		const listed = await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
		await say(talker, tall("a line under the list"));
		await awaitBubble(phone, "a line under the list", READER);
		await twoFrames(phone);
		const underList = await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
		if (underList !== listed) fail(`the page was scrolled from ${listed} to ${underList} under the room list`);
		await rowsAtRest(phone, READER);
		await holdMoves(phone, true);
		await phone.locator("#roomList .room-open").filter({ hasText: PHONE_ROOM }).click();
		await shows(phone, PHONE_ROOM);
		// The page is written back to where the room was left in the pass that
		// would start a travel, so a row on its way is on show once it is there.
		await phone.waitForFunction(
			(top) => Math.abs(document.querySelector(".log-scroll")!.scrollTop - top) <= 1,
			left,
			{ timeout: 10_000 },
		).catch(async () =>
			fail(
				`a room left ${left}px down came back at ${await phone.evaluate(() =>
					document.querySelector(".log-scroll")!.scrollTop
				)}px from the list`,
			)
		);
		const opened = await rowTravels(phone);
		if (opened.length > 0) fail(`a room opened from the list traveled into place: ${JSON.stringify(opened)}`);
		await holdMoves(phone, false);

		// A phone turned on its side has room for the wide layout, where the
		// conversation scrolls in a region of its own. A reader at the end is
		// at the end of whichever region scrolls, and turning the phone
		// upright under Settings is no scroll of theirs.
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, Number.MAX_SAFE_INTEGER));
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
		await phone.waitForFunction(() => matchMedia("(max-width: 820px)").matches);
		await twoFrames(phone);
		await closeSheet(phone);
		await atFoot(phone, READER);

		// A reader on an earlier line is on that line in whichever region
		// scrolls, though the lines wrap anew at each width: the same share
		// of the same line is above what they see.
		await phone.evaluate(() =>
			document.querySelector(".log-scroll")!.scrollTo(
				0,
				Math.round(document.querySelector(".log-scroll")!.scrollHeight / 3),
			)
		);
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
					if (region.scrollHeight <= region.clientHeight || (innerWidth > 820) !== wide) return false;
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
		// sheet goes, and the reader is on their line then. What the page is
		// owed upright is no position on its side, so a turn back under the
		// same Settings puts them on their line there too.
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		const upright = async () => {
			await phone.setViewportSize({ width: 360, height: 640 });
			await phone.waitForFunction(() => matchMedia("(max-width: 820px)").matches);
			await twoFrames(phone);
		};
		await upright();
		await phone.setViewportSize({ width: 900, height: 414 });
		await stays(true, "back on its side under Settings");
		await twoFrames(phone);
		await upright();
		await closeSheet(phone);
		await stays(false, "upright under Settings");
	} finally {
		for (const tab of [phone, talker]) await tab.context().close();
	}
}
