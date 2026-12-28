// The Operations page under a finger.
//
// Every pane a reader holds is measured on the narrowest phone, where the pane
// names run on to a second row and each list stacks its actions under its
// rows. No control's touch size may reach over a neighbor, no page may slide
// sideways, and every page starts where the others do.

import type { Browser, Page } from "playwright";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { waitForFiniteAnimations } from "../support/animations.ts";
import { takeCapability } from "./capability_set.ts";
import { sidewaysReach } from "./sideways.ts";
import { coveredNeighbors } from "./touch_targets.ts";

/** The header's own inset, `--page-gutter` in page.css. */
const GUTTER = 20;

/** Where a page's first words stand from the corner of what scrolls. */
function firstWords(tab: Page): Promise<{ left: number; top: number }> {
	return tab.evaluate(() => {
		const page = document.querySelector(".ops-main")!;
		page.scrollTop = 0;
		const head = document.querySelector(".ops-head .lead, .ops-back")!;
		const words = document.createRange();
		words.selectNodeContents(head.lastChild!);
		const from = page.getBoundingClientRect();
		return {
			left: head.getBoundingClientRect().left - from.left,
			top: words.getBoundingClientRect().top - from.top,
		};
	});
}

export async function runTouchScene(
	browser: Browser,
	port: number,
	held: readonly (readonly [toggle: string, link: string])[],
): Promise<void> {
	const context = await browser.newContext({ viewport: { width: 1280, height: 860 }, hasTouch: true });
	try {
		const tab = await joinAs(browser, port, "thumb-ops", { context });
		if (!await tab.evaluate(() => matchMedia("(pointer: coarse)").matches)) {
			fail("the Operations touch scene did not present a coarse pointer");
		}
		await tab.click("#settingsBtn");
		await tab.click("#holdingsTab");
		await tab.waitForSelector("#holdingsPanel", { state: "attached" });
		for (const [toggle, link] of held) await takeCapability(tab, toggle, link);
		await tab.click("#opsBtn");
		await tab.waitForSelector("#opsNav");
		await tab.setViewportSize({ width: 320, height: 640 });
		const panes = await tab.locator("#opsNav a").count();
		if (panes !== held.length) fail(`${held.length} held capabilities drew ${panes} panes on a phone`);
		const found: string[] = [];
		const measure = async (name: string) => {
			for (const line of [...await coveredNeighbors(tab, "body"), ...await sidewaysReach(tab, "body")]) {
				found.push(`${name}: ${line}`);
			}
			const { left, top } = await firstWords(tab);
			if (Math.abs(left - GUTTER) > 1 || top < GUTTER || top > GUTTER + 6) {
				found.push(`${name}: its first words stand ${left}px in and ${top}px down, not on the page's gutter`);
			}
		};
		for (let at = 0; at < panes; at += 1) {
			const pane = tab.locator("#opsNav a").nth(at);
			const name = (await pane.textContent() ?? "").trim();
			await pane.tap();
			await tab.locator("#opsNav a.here").filter({ hasText: name }).waitFor();
			await tab.locator(".ops-main .ops-section, .ops-main .well").first().waitFor();
			// The page is measured with its lists, never with their placeholders.
			await tab.locator(".ops-main .ops-loading-line").first().waitFor({ state: "detached" });
			await waitForFiniteAnimations(tab);
			await measure(name);
			// The operator's lists again, with rows ticked and the question asked.
			const all = tab.locator("#operatorChoiceAll-stewardships");
			if (await all.count() > 0) {
				await all.tap();
				await tab.locator("#operatorChoiceAsk-stewardships").tap();
				await tab.locator("#operatorChoiceGo-stewardships").waitFor();
				await waitForFiniteAnimations(tab);
				await measure(`${name}, with rooms ticked`);
				await all.tap();
				await tab.locator("#operatorChoiceGo-stewardships").waitFor({ state: "detached" });
			}
			if (await tab.locator("#deploymentOpsDoor").count() === 0) continue;
			await tab.tap("#deploymentOpsDoor");
			await tab.waitForSelector("#opsBack");
			await waitForFiniteAnimations(tab);
			await measure("Deployment");
			await tab.tap("#opsBack");
			await tab.waitForSelector("#deploymentOpsDoor");
		}
		if (found.length > 0) fail(`the Operations page fails a finger on a phone:\n${found.join("\n")}`);
	} finally {
		await context.close();
	}
}
