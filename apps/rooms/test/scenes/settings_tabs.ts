// Settings tab layout checks shared by page-sized browser scenarios.

import type { Page, Request } from "playwright";
import { waitForFiniteAnimations } from "../support/animations.ts";
import { fail } from "../support/fail.ts";
import { inkContrast } from "../support/ink_contrast.ts";

export async function provePhoneSettingsTabs(page: Page): Promise<void> {
	const shape = await page.evaluate(() => {
		const bar = document.querySelector<HTMLElement>('.tabs[data-count="3"]');
		const ids = ["sessionTab", "holdingsTab", "connectionTab"];
		if (bar == null) return null;
		const bounds = bar.getBoundingClientRect();
		const cells = ids.map((id) => document.getElementById(id)?.getBoundingClientRect()).filter((cell) =>
			cell != null
		);
		return {
			count: cells.length,
			inside: cells.every((cell) => cell.left >= bounds.left - 1 && cell.right <= bounds.right + 1),
			oneRow: cells.length === 3 && cells.every((cell) => Math.abs(cell.top - cells[0].top) <= 1),
			usable: cells.every((cell) => cell.height >= 34),
		};
	});
	if (
		shape == null || shape.count !== 3 || !shape.inside || !shape.oneRow || !shape.usable
	) fail(`the Settings tabs do not fit one usable phone row: ${JSON.stringify(shape)}`);
}

/** The Session card's acts lie as entries: a row's acts share one line, the
 * line its subject is named on at desktop width (under it on a phone), and
 * end on the column's right edge, so no act wraps off on its own. Its rows are spaced exactly like
 * "Where this browser works": no rule between them, the same gap. */
export async function proveSessionActsLieAsEntries(page: Page): Promise<void> {
	const shown = await page.evaluate(() => document.querySelector('.tabs .tab[aria-selected="true"]')?.id ?? null);
	await page.click("#sessionTab");
	await page.locator('#sessionPanel [aria-labelledby="currentSessionLegend"] > .entries').waitFor();
	const shape = await page.evaluate(() => {
		const list = document.querySelector<HTMLElement>('[aria-labelledby="currentSessionLegend"] > .entries');
		const moves = document.querySelector<HTMLElement>(".session-moves .entries");
		if (list == null || moves == null) return null;
		const spacing = (of: HTMLElement) => {
			const rows = [...of.querySelectorAll<HTMLElement>(":scope > .entry")].slice(1).map((row) =>
				getComputedStyle(row)
			);
			return JSON.stringify([
				getComputedStyle(of).rowGap,
				...new Set(rows.map((row) => `${row.borderTopWidth}/${row.paddingTop}`)),
			]);
		};
		const spacedLikeMoves = spacing(list) === spacing(moves);
		const right = list.getBoundingClientRect().right;
		return {
			spacedLikeMoves,
			rows: [...list.querySelectorAll<HTMLElement>(":scope > .entry")].map((row) => {
				const name = row.querySelector<HTMLElement>(".entry-name")!.getBoundingClientRect();
				const acts = [...row.querySelectorAll<HTMLElement>(".actions > .button")].map((act) =>
					act.getBoundingClientRect()
				);
				return {
					acts: acts.length,
					atEdge: acts.length > 0 && Math.abs(acts.at(-1)!.right - right) <= 1,
					oneLine: acts.every((act) => Math.abs(act.top - acts[0].top) <= 1),
					onNameLine: acts.every((act) => act.top < name.bottom && name.top < act.bottom),
					underName: acts.every((act) => act.top >= name.bottom - 1),
				};
			}),
		};
	});
	if (shown != null && shown !== "sessionTab") await page.click(`#${shown}`);
	const narrow = (page.viewportSize()?.width ?? 1280) <= 520;
	if (shape == null || shape.rows.length < 2) {
		fail(`the Session card did not list its acts as entries: ${JSON.stringify(shape)}`);
	}
	const { rows, spacedLikeMoves } = shape;
	if (!spacedLikeMoves) fail("the Session card's acts are not spaced like the session moves under it");
	if (rows.some((row) => !row.atEdge || !row.oneLine || !(narrow ? row.underName : row.onNameLine))) {
		fail(`a Session act left its entry line or the column edge: ${JSON.stringify(rows)}`);
	}
}

/** No Settings tab offers a row of more than two acts. Two fit a card at any
 * width. A third wrapped into a ragged second row, and a well that offers more
 * gives each act its own entry line instead. */
export async function proveActionRowsStayShort(page: Page): Promise<void> {
	const shown = await page.evaluate(() => document.querySelector('.tabs .tab[aria-selected="true"]')?.id ?? null);
	const crowded: string[] = [];
	const panels = [
		["sessionTab", "#currentSessionLegend"],
		["holdingsTab", "#liveHoldingsLegend"],
		["connectionTab", "#serverLegend"],
	];
	for (const [id, ready] of panels) {
		if (await page.$(`#${id}`) == null) continue;
		await page.click(`#${id}`);
		await page.locator(ready).waitFor();
		crowded.push(
			...await page.evaluate(() =>
				[...document.querySelectorAll<HTMLElement>('dialog[open] [role="tabpanel"]:not([hidden]) .actions')]
					.filter((row) => row.offsetParent != null && row.querySelectorAll(":scope > .button").length > 2)
					.map((row) => row.textContent?.trim() ?? "")
			),
		);
	}
	if (shown != null) await page.click(`#${shown}`);
	if (crowded.length > 0) fail(`a Settings row offers more than two acts: ${JSON.stringify(crowded)}`);
}

export async function proveSelectedTabContrast(page: Page): Promise<void> {
	await page.mouse.move(0, 0);
	await page.evaluate(() => (document.activeElement as HTMLElement | null)?.blur());
	const previous = await page.getAttribute("html", "data-theme");
	const failures: string[] = [];
	for (const appearance of ["light", "dark"] as const) {
		await page.evaluate((theme) => document.documentElement.setAttribute("data-theme", theme), appearance);
		await waitForFiniteAnimations(page);
		const measured = await inkContrast(page, '.tabs .tab[aria-selected="true"]');
		if (measured === null) failures.push(`the chosen tab could not be measured in ${appearance}`);
		else if (measured.ratio < 4.5) {
			failures.push(`the chosen tab is ${measured.ratio.toFixed(2)}:1 in ${appearance} (${measured.saw})`);
		}
	}
	await page.evaluate((theme) => {
		if (theme === null) document.documentElement.removeAttribute("data-theme");
		else document.documentElement.setAttribute("data-theme", theme);
	}, previous);
	if (failures.length > 0) {
		fail(`the chosen tab does not clear 4.5 to 1 for small text: ${failures.join("; ")}`);
	}
}

/** A tab, Help and the parts catalog are each fetched when the reader opens
 * them. A pointer crossing the way to one on its way elsewhere fetches nothing. */
export async function proveOpenedPartsFetched(page: Page, open: () => Promise<void>): Promise<void> {
	const asked: string[] = [];
	const note = (request: Request) => {
		const part = /\/(Session|Holdings|Connection|HelpPanel|KitchenBundle|OpsPage)-[\w-]+\.js$/.exec(request.url());
		if (part != null) asked.push(part[1]);
	};
	const fetched = (wanted: string, after: string) => {
		if (asked.splice(0).join() !== wanted) fail(`${after} did not fetch just ${wanted || "nothing"}`);
	};
	const cross = async (what: string) => {
		const box = await page.locator(what).boundingBox();
		if (box == null) return fail(`${what} is not on screen to cross`);
		const middle = box.y + box.height / 2;
		await page.mouse.move(box.x, middle);
		await page.mouse.move(box.x + box.width, middle, { steps: 40 });
	};
	page.on("request", note);
	await open();
	await page.locator("#sessionPanel #currentSessionLegend").waitFor();
	fetched("Session", "opening Settings on its Session tab");
	await cross("dialog[open] .tabs");
	await cross("dialog[open] .settings-toggles");
	for (const tab of await page.locator("dialog[open] .tabs [role=tab]").all()) await tab.focus();
	// Manage opens another dialog. Its own body needs to answer the press,
	// even while the Settings page behind it is already complete.
	const list = /\/SessionAccessList-[\w-]+\.js$/;
	const release = Promise.withResolvers<void>();
	await page.route(list, async (route) => {
		await release.promise;
		await route.continue();
	});
	try {
		await page.click("#sessionAccessOpen");
		await page.locator("dialog[open] .session-access-modal [role=status] .lead-line")
			.waitFor({ timeout: 300 })
			.catch(() => fail("Manage opened without a visible wait inside Session access"));
	} finally {
		release.resolve();
	}
	await page.locator("#sessionControlsTitle").waitFor();
	if (await page.locator(".session-access-modal .ops-loading").count()) fail("Manage kept its wait over the list");
	await page.unroute(list);
	await page.keyboard.press("Escape");
	await page.locator("#sessionAccessTitle").waitFor({ state: "detached" });
	/** Press `what` with its part held back. The press is answered at once, and
	 * the card stays where it was until the part comes. */
	const slowly = async (what: string, part: RegExp, waiting: string, there: string) => {
		const held = Promise.withResolvers<void>();
		await page.route(part, async (route) => {
			await held.promise;
			await route.continue();
		});
		const top = async () => (await page.locator("dialog[open] .modal-card").boundingBox())?.y ?? NaN;
		await waitForFiniteAnimations(page);
		const stood = await top();
		await page.click(what);
		await page.locator(waiting).waitFor({ timeout: 300 })
			.catch(() => fail(`${what} did not say that its part was being fetched when it was pressed`));
		const moved = await top() - stood;
		if (!(Math.abs(moved) < 1)) fail(`the card moved ${moved}px while ${what} was being fetched`);
		if (await page.locator("dialog[open] [role=tabpanel]").count() > 1) {
			fail(`the tab the reader left stood under what ${what} opens`);
		}
		held.resolve();
		await page.locator(there).waitFor();
		await page.unroute(part);
	};
	await slowly(
		"#connectionTab",
		/\/Connection-[\w-]+\.js$/,
		"#connectionPanel .ops-loading .lead-line",
		"#serverLegend",
	);
	fetched("Connection", "crossing the tabs and opening one");
	await page.click("#helpBtn");
	await page.click("#helpGlossaryTab");
	await cross("#glossarySecret");
	await page.click("#helpAboutTab");
	fetched("HelpPanel", "reading Help past the way to the parts catalog");
	await page.click("#helpGlossaryTab");
	await slowly(
		"#glossarySecret",
		/\/KitchenBundle-[\w-]+\.js$/,
		"dialog[open] .chunk-loading .lead-line",
		"#kitchenSink",
	);
	fetched("KitchenBundle", "opening the parts catalog");
	await page.click("#kitchenBack");
	await page.click("#helpAboutTab");
	await page.click("#helpClose");
	await page.click("#sessionTab");
	await page.locator("#currentSessionLegend").waitFor();
	page.off("request", note);
}
