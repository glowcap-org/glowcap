// Where a browser works next is one question with four answers on an attached
// session: a saved workspace, another session, this browser, or off this one. Each names itself on
// one line with the act that takes it and says underneath what taking it
// does, and every act keeps the column's right edge.

import type { Page } from "playwright";
import { fail } from "../support/fail.ts";

/** From the Session tab with unsaved work, keep editing the current workspace. */
export async function keepWorkspace(page: Page): Promise<void> {
	const pinned = () => page.evaluate(() => sessionStorage.getItem("rooms.managed-tab"));
	const prior = await pinned();
	await page.click("#sessionBrowseWorkspaces");
	await page.click("#workspaceChoiceSeparate");
	await page.click("#settingsUnsavedKeep");
	await page.waitForSelector("#settingsUnsavedTitle", { state: "detached" });
	await page.keyboard.press("Escape");
	await page.waitForSelector("#workspaceChoiceTitle", { state: "detached" });
	if (!prior || await pinned() !== prior) fail("cancelling the switch changed the pinned workspace");
}

interface Row {
	readonly acts: number;
	readonly ruled: boolean;
	readonly button: { left: number; right: number; top: number; bottom: number } | null;
	/** Whether the act shares the line its destination is named on, rather than
	 * folding under it with a hole beside itself. */
	readonly onTheNameLine: boolean;
}

interface MoveLayout {
	readonly container: { left: number; right: number };
	readonly rows: Row[];
}

async function layout(page: Page): Promise<MoveLayout | null> {
	return await page.evaluate(() => {
		const well = document.querySelector<HTMLElement>(".session-moves");
		const list = well?.querySelector<HTMLElement>(".entries");
		if (well == null || list == null) return null;
		// The list's own box, not the well's: the well pays the card's padding,
		// and every row inside it lines up against the column that leaves.
		const container = list.getBoundingClientRect();
		const box = (el: HTMLElement | null) => {
			if (el == null) return null;
			const bounds = el.getBoundingClientRect();
			return { left: bounds.left, right: bounds.right, top: bounds.top, bottom: bounds.bottom };
		};
		return {
			container: { left: container.left, right: container.right },
			rows: [...well.querySelectorAll<HTMLElement>(".entries > .entry")].map((row) => {
				const button = box(row.querySelector<HTMLElement>(".entry-head > .actions > .button"));
				const name = box(row.querySelector<HTMLElement>(".entry-name"));
				return {
					acts: row.querySelectorAll(".entry-head > .actions > .button").length,
					ruled: getComputedStyle(row).borderTopWidth === "1px",
					button,
					onTheNameLine: button != null && name != null &&
						button.top < name.bottom && name.top < button.bottom,
				};
			}),
		};
	});
}

export async function proveSharedSessionMoveLayout(page: Page): Promise<void> {
	// The Session pane loads when it first opens, so its list is measured
	// once it is there.
	await page.locator(".session-moves .entries").waitFor();
	const wide = await layout(page);
	if (
		wide == null || wide.rows.length !== 4 ||
		// One answer, one act, on the line the answer is named on.
		wide.rows.some((row) => row.acts !== 1 || row.button == null || !row.onTheNameLine) ||
		// Every act on the column's right edge, and each answer under the last.
		wide.rows.some((row) => Math.abs(row.button!.right - wide.container.right) > 1) ||
		wide.rows.some((row, at) => at > 0 && row.button!.top <= wide.rows[at - 1].button!.bottom)
	) fail(`Where this browser works did not list its destinations: ${JSON.stringify(wide)}`);

	const prior = page.viewportSize();
	await page.setViewportSize({ width: 390, height: 720 });
	const narrow = await layout(page);
	if (
		narrow == null || narrow.rows.length !== 4 ||
		// A phone gives the name its own line and puts the act under it.
		narrow.rows.some((row) => row.button == null)
	) fail(`Where this browser works did not become a clean phone stack: ${JSON.stringify(narrow)}`);
	if (prior != null) await page.setViewportSize(prior);
}

export async function proveSeparateWorkspaceOpensSetup(
	page: Page,
): Promise<void> {
	const here = new URL(page.url());
	if (!here.pathname.startsWith("/ops")) {
		here.pathname = "/ops";
		await page.goto(here.href);
		await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
		await page.waitForSelector("#opsPage");
	}
	if (await page.locator("#settingsTitle").isVisible() !== true) {
		await page.click("#settingsBtn");
		await page.waitForSelector("#settingsTitle");
	}
	await page.click("#sessionTab");
	// This workspace stays saved, so setting up another asks nothing.
	await page.click("#sessionBrowseWorkspaces");
	await page.evaluate(() => {
		new MutationObserver((records) => {
			for (const record of records) {
				for (const node of record.addedNodes) {
					if (!(node instanceof Element)) continue;
					if (node.classList.contains("crash") || node.querySelector(".crash") != null) {
						console.error("rooms: crash card presented");
					}
				}
			}
		}).observe(document.documentElement, { subtree: true, childList: true });
	});
	// Under the cover, nothing of the page it leaves may still be drawn.
	await page.evaluate(() => {
		new MutationObserver(() => {
			const cover = document.querySelector(".boot-handoff");
			const drawn = [...document.body.querySelectorAll("*")].filter((element) =>
				!cover?.contains(element) && element.closest(".mycelium-layer") == null &&
				element.checkVisibility({ visibilityProperty: true })
			);
			if (cover == null || drawn.length > 0) {
				console.error(
					`rooms: drawn under the cover: ${
						drawn.slice(0, 4).map((el) => el.className || el.id || el.tagName)
					}`,
				);
			}
		}).observe(document.documentElement, { attributes: true, attributeFilter: ["data-boot"] });
	});
	const reasons: string[] = [];
	const note = (text: string) => {
		if (
			text.includes("drawn under the cover") ||
			text.includes("without an established session") ||
			text.includes("The page ran into a problem") ||
			text.includes("a boundary caught a render error") ||
			text.includes("crash card presented") ||
			text.includes("Rendered fewer hooks than expected") ||
			text.includes("change in the order of Hooks")
		) {
			reasons.push(text);
		}
	};
	const onPageError = (error: Error) => note(error.message);
	const onConsole = (message: { text(): string }) => note(message.text());
	page.on("pageerror", onPageError);
	page.on("console", onConsole);
	try {
		await Promise.all([
			page.waitForNavigation({ waitUntil: "domcontentloaded" }),
			page.click("#workspaceChoiceSeparate"),
		]);
	} finally {
		page.off("pageerror", onPageError);
		page.off("console", onConsole);
	}
	if (reasons.length > 0) fail(`returning to session setup went wrong: ${reasons.join("; ")}`);
	await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await page.waitForSelector("#sessionSetup");
	const path = new URL(page.url()).pathname;
	if (path !== "/") fail(`returning to session setup kept ${path}`);
}
