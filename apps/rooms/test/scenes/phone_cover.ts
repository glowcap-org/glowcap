// A covered conversation keeps its reader where they were as lines arrive: at
// the end if they were there, and on their line if they were not.
// Turning the phone should preserve the line being read even under Settings.

import type { Browser, Page } from "playwright";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { awaitBubble, openDmTo, say } from "./harness.ts";
import { countMoves, holdMoves, rowsAtRest, sees, tall } from "./log_travel.ts";

const PHONE_ROOM = "travel-phone";
const READER = "phone-reader";
const TALKER = "phone-talker";

/** How far the page's end is below what the phone shows. */
function footGap(tab: Page): Promise<number> {
	return tab.evaluate(() => {
		const root = document.querySelector(".log-scroll")!;
		return root.scrollHeight - root.clientHeight - root.scrollTop;
	});
}

/** How far the page's start is above what the phone shows. */
function headGap(tab: Page): Promise<number> {
	return tab.evaluate(() => document.querySelector(".log-scroll")!.scrollTop);
}

/** Wait until the page shows its start. */
async function atHead(tab: Page, why: string): Promise<void> {
	await tab.waitForFunction(
		() => document.querySelector(".log-scroll")!.scrollTop <= 1,
		undefined,
		{ timeout: 10_000 },
	).catch(async () => fail(`${why}, ${await headGap(tab)}px down`));
}

/** The page ends at its foot, with no row still on its way to its place. */
async function atFoot(tab: Page, who: string): Promise<void> {
	await rowsAtRest(tab, who);
	await tab.waitForFunction(
		() => {
			const root = document.querySelector(".log-scroll")!;
			return root.scrollHeight > root.clientHeight && root.scrollHeight - root.clientHeight - root.scrollTop <= 1;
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

/** The line at the top of what the phone shows, and what share of it is above. */
function reads(): { line: string | null; above: number } | null {
	const log = document.querySelector("#log");
	if (log == null || log.parentElement == null) return null;
	const top = Math.max(log.parentElement.getBoundingClientRect().top, 0);
	const line = [...log.querySelectorAll("[data-chat-line]")]
		.find((each) => each.getBoundingClientRect().bottom >= top + 1);
	if (line == null) return null;
	const box = line.getBoundingClientRect();
	return { line: line.getAttribute("data-chat-line"), above: Math.max(0, top - box.top) / box.height };
}

/** How far each row of the log that carries a move travels. */
function rowTravels(tab: Page): Promise<number[]> {
	return tab.evaluate(() =>
		[...document.querySelectorAll("#log > *")].flatMap((row) =>
			row.getAnimations().flatMap((move) => {
				const frames = move.effect instanceof KeyframeEffect ? move.effect.getKeyframes() : [];
				const by = frames.map((frame) =>
					Number(/translateY\((-?[\d.]+)px\)/.exec(String(frame.transform))?.[1] ?? 0)
				)
					.find((px) => px !== 0);
				return by ?? [];
			})
		)
	);
}

/** A wrapped draft grows in place and clearing it gives the log its space back. */
async function wrapDraft(phone: Page): Promise<void> {
	const field = phone.locator("#line");
	const height = () => field.evaluate((box) => box.clientHeight);
	const empty = await height();
	await field.fill("a draft that wraps across the phone ".repeat(3));
	await twoFrames(phone);
	const wrapped = await height();
	if (wrapped <= empty) fail("the phone clipped a wrapped draft");
	if (await field.evaluate((box) => CSS.supports("field-sizing", "content") && box.style.height !== "")) {
		fail("the composer overrode the browser's draft height");
	}
	await atFoot(phone, READER);
	await field.fill("");
	await twoFrames(phone);
	if (await height() !== empty) fail("clearing the draft left the composer expanded");
	await atFoot(phone, READER);
}

/** A phone covered by a sheet shows the same place when the sheet goes. */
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
		await wrapDraft(phone);

		// Lines that land under a sheet keep the page at its end there, so it
		// is already where the reader left it when the sheet goes.
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		for (const at of [1, 2, 3]) {
			await say(talker, `covered line ${at}`);
			await awaitBubble(phone, `covered line ${at}`, READER);
		}
		await atFoot(phone, READER);
		await holdMoves(phone, true);
		await closeSheet(phone);
		await twoFrames(phone);
		const uncovered = await rowTravels(phone);
		if (uncovered.length > 0) fail(`rows moved as the sheet went: ${JSON.stringify(uncovered)}`);
		// The same reading sees the move an ordinary line makes.
		await say(talker, "a line with no sheet");
		await awaitBubble(phone, "a line with no sheet", READER);
		if ((await rowTravels(phone)).length === 0) {
			fail("a line landing in plain sight moved no row this proof can see");
		}
		await holdMoves(phone, false);
		await atFoot(phone, READER);

		// The members sheet covers the page as a dialog does.
		await phone.click("#membersToggle");
		await phone.waitForSelector(".app.members-open");
		await say(talker, tall("a line under the members"));
		await awaitBubble(phone, "a line under the members", READER);
		await atFoot(phone, READER);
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
		await atHead(phone, "a reader who scrolled to the top and raised the members sheet came back");

		// A conversation shown under the sheet ends at its own foot, though the
		// reader had left the end of the one before it.
		await openDmTo(talker, READER);
		// Short enough that its foot is within a glide of its top.
		await say(talker, tall("direct line", 10));
		await phone.waitForSelector("#dmList .dm-open", { state: "attached", timeout: 30_000 });
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, 0));
		await atHead(phone, "the room did not scroll to its top");
		if ((await phone.textContent("#roomName"))?.trim() === TALKER) fail("the direct line opened by itself");
		await phone.click("#settingsBtn");
		await phone.locator("#settingsTitle").waitFor();
		await showDirect(phone);
		await awaitBubble(phone, "direct line", READER);
		// The reader first sees it where it ends, so none of its rows travel
		// as the sheet goes.
		await atFoot(phone, READER);
		await holdMoves(phone, true);
		await closeSheet(phone);
		await twoFrames(phone);
		const arrived = await rowTravels(phone);
		if (arrived.length > 0) {
			fail(`a conversation first shown under the sheet traveled into place: ${JSON.stringify(arrived)}`);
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
		await atHead(phone, "the direct line did not scroll to its top");
		await twoFrames(phone);
		await directUnderSheet(phone);
		await say(talker, "a third direct line");
		await awaitBubble(phone, "a third direct line", READER);
		await closeSheet(phone);
		await rowsAtRest(phone, READER);
		await atHead(phone, "a conversation left at its top came back");

		// The room list covers the page as a sheet does. A room opened from it
		// comes back to the line it was left on, with no row traveling there.
		await showRoom(phone);
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollBy(0, -300));
		await twoFrames(phone);
		const left = await phone.evaluate(reads);
		if (left?.line == null) fail("the room is too short to be left on a line above its end");
		await showDirect(phone);
		await atHead(phone, "the direct line left at its top came back");
		await phone.evaluate(() => document.querySelector(".log-scroll")!.scrollTo(0, Number.MAX_SAFE_INTEGER));
		await atFoot(phone, READER);
		await twoFrames(phone);
		await phone.click("#roomsRailToggle");
		await phone.waitForSelector(".app.show-list");
		await say(talker, tall("a line under the list"));
		await awaitBubble(phone, "a line under the list", READER);
		await atFoot(phone, READER);
		await holdMoves(phone, true);
		await phone.locator("#roomList .room-open").filter({ hasText: PHONE_ROOM }).click();
		await shows(phone, PHONE_ROOM);
		await twoFrames(phone);
		const opened = await rowTravels(phone);
		if (opened.length > 0) fail(`a room opened from the list traveled into place: ${JSON.stringify(opened)}`);
		await holdMoves(phone, false);
		await rowsAtRest(phone, READER);
		await phone.waitForFunction(
			() => document.querySelector("#log")!.getAnimations().length === 0,
			undefined,
			{ timeout: 10_000 },
		);
		const back = await phone.evaluate(reads);
		if (back?.line !== left.line || Math.abs(back.above - left.above) > .05) {
			fail(`a room left at ${JSON.stringify(left)} came back at ${JSON.stringify(back)}`);
		}

		// Switch in the same task, before the browser dispatches scroll.
		const lastTop = await phone.evaluate(() => {
			const log = document.querySelector(".log-scroll")!;
			const before = log.scrollTop;
			log.scrollBy(0, 120);
			const top = log.scrollTop;
			if (top === before) throw new Error("the room did not scroll before switching");
			document.querySelector<HTMLElement>("#dmList .dm-open")!.click();
			return top;
		});
		await shows(phone, TALKER);
		await showRoom(phone);
		const restored = await phone.locator(".log-scroll").evaluate((log) => log.scrollTop);
		if (Math.abs(restored - lastTop) > 1) fail(`the room switched at ${lastTop} and returned at ${restored}`);

		// The log element is shared. A jump still drawing the room must never
		// carry the next conversation below the screen.
		await holdMoves(phone, true);
		await phone.click("#jump");
		const gliding = () => phone.locator("#log").evaluate((log) => getComputedStyle(log).transform !== "none");
		if (!await gliding()) fail("the jump did not start a glide");
		await showDirect(phone);
		if (await gliding()) fail("the direct line inherited the room's unfinished glide");
		await holdMoves(phone, false);
		await showRoom(phone);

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
					region.scrollHeight - region.clientHeight - region.scrollTop <= 2;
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
		// Turns under Settings keep the reader on that line too, on its side
		// and upright.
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
