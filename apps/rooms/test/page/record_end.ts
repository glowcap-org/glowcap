// An opened record opens at its newest line and keeps its reader there while
// what is in it arrives late, and leaves a reader who scrolled up on the line
// they were reading.
import type { Browser, Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { fail } from "../support/fail.ts";
import { GLIDING } from "../../web/ui/behavior/end_scroll.ts";
import { OPEN } from "../../web/ui/behavior/motion.ts";
import { cardRise } from "./card_growth.ts";

declare const notices: NoticesPage;

/** Change the record, with what loads late in its first and last rows now
 * `late` tall, as a picture is once it is here. Then read each of the next
 * frames as it is drawn: how far the reader is from the end, and where row
 * `at` stands. */
function drawn(page: Page, record: { rows: number; late: number }, at: number) {
	return page.evaluate(async ([record, at]) => {
		notices.show({ record: { rows: record.rows } });
		const late = document.querySelectorAll<HTMLElement>(".live-scroll .late");
		for (const part of [late[0], late[late.length - 1]]) part.style.height = `${record.late}px`;
		const frames: { short: number; top: number }[] = [];
		for (let frame = 0; frame < 12; frame++) {
			// A frame's own layout answers run after its callbacks, so what it
			// drew is read once it is over.
			await new Promise((next) => requestAnimationFrame(() => setTimeout(next)));
			const region = document.querySelector(".live-scroll")!;
			const body = region.firstElementChild as HTMLElement;
			frames.push({
				short: body.offsetHeight - region.clientHeight - region.scrollTop,
				top: region.querySelector(`[data-row="${at}"]`)!.getBoundingClientRect().top,
			});
		}
		return frames;
	}, [record, at] as const);
}

async function recordEnd(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
) {
	const worst = (frames: { short: number }[]) => Math.max(...frames.map(({ short }) => Math.abs(short)));
	for (
		const [what, record] of [
			["opened", { rows: 60, late: 0 }],
			["whose last row filled in", { rows: 60, late: 300 }],
			["whose last row shrank", { rows: 60, late: 20 }],
			["with new rows and one above filling in", { rows: 75, late: 120 }],
		] as const
	) {
		const short = worst(await drawn(page, record, 0));
		if (short > 1) fail(`a record ${what} was drawn ${short}px from its end`);
	}
	// A row that lands sends the others on from where they stood, once the card
	// has opened.
	await page.waitForTimeout(OPEN.duration);
	const { stood, first, last } = await page.evaluate(async () => {
		const top = () => document.querySelector('[data-row="70"]')!.getBoundingClientRect().top;
		const stood = top();
		notices.show({ record: { rows: 76 } });
		while (document.querySelector('[data-row="75"]') == null) {
			await new Promise((next) => setTimeout(next));
		}
		const row = document.querySelector('[data-row="70"]')!;
		const moves = row.getAnimations();
		for (const move of moves) move.currentTime = 0;
		const first = top();
		for (const move of moves) move.finish();
		return { stood, first, last: top() };
	});
	if (Math.abs(first - stood) > 1) fail(`a row landing moved the one above it ${first - stood}px at once`);
	if (stood - last < 39) fail(`a row landing at a record's end moved the one above it only ${stood - last}px`);
	const region = page.locator(".live-scroll");
	// While a scroll may still glide the page leaves its position alone, so the
	// change waits for the reader to have stopped.
	const stopped = region.evaluate((region, gliding) =>
		new Promise<void>((done) => {
			let still: ReturnType<typeof setTimeout> | undefined;
			region.addEventListener("scroll", () => {
				clearTimeout(still);
				if (region.scrollHeight - region.clientHeight - region.scrollTop > 400) {
					still = setTimeout(done, gliding);
				}
			});
		}), GLIDING);
	await region.hover();
	await page.mouse.wheel(0, -500);
	await stopped;
	const before = await page.locator('[data-row="60"]').evaluate((row) => row.getBoundingClientRect().top);
	const moved = await drawn(page, { rows: 90, late: 260 }, 60);
	const by = Math.max(...moved.map(({ top }) => Math.abs(top - before)));
	if (by > 1) fail(`a reader who scrolled up a record was moved ${by}px by rows landing and one above filling in`);
	await show({ record: null });
}

/** A reader who left a log a little short of its end, and comes back to a
 * window tall enough to show the end from there, is kept at it. */
async function returnedToEnd(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
) {
	const short = () =>
		page.evaluate(async () => {
			await new Promise((next) => requestAnimationFrame(() => setTimeout(next)));
			const region = document.getElementById("returned")!;
			return region.scrollHeight - region.clientHeight - region.scrollTop;
		});
	for (const [top, away] of [[2000, 0], [1000, 1000]]) {
		await show({ returned: { rows: 60, top } });
		if (await short() !== away) fail(`a log left at ${top} opened ${await short()}px from its end`);
		await show({ returned: { rows: 65, top } });
		const now = await short();
		const wanted = away === 0 ? 0 : away + 200;
		if (now !== wanted) fail(`five new rows left the reader of a log ${now}px from its end, not ${wanted}px`);
		await show({ returned: null });
	}
	// Dismissing the keyboard uncovers the last row without moving scrollTop.
	await show({ returned: { rows: 15, top: 0 } });
	if (await short() !== 200) fail("the short window already showed the last row");
	await page.locator("#returned").evaluate((log) => log.style.height = "600px");
	if (await short() !== 0) fail("the taller window did not uncover the last row");
	await show({ returned: { rows: 20, top: 0 } });
	if (await short() !== 0) fail("new lines left the reader behind after the window grew");
	await show({ returned: null });
}

/** What only a page wearing its own styles can show of the cards over it. */
export async function drawnCards(browser: Browser, url: string) {
	for (const anchors of [true, false]) {
		const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });
		page.setDefaultTimeout(10_000);
		if (!anchors) {
			await page.addInitScript(() => {
				CSS.supports = () => false;
			});
		}
		await page.goto(url);
		await page.waitForSelector("#act");
		// A browser without scroll anchoring leaves the reader's line to the page.
		if (!anchors) await page.addStyleTag({ content: "* { overflow-anchor: none }" });
		const show = (patch: Parameters<NoticesPage["show"]>[0]) =>
			page.evaluate((patch) => notices.show(patch), patch);
		if (anchors) await cardRise(page, show);
		await recordEnd(page, show);
		await returnedToEnd(page, show);
		await page.close();
	}
}
