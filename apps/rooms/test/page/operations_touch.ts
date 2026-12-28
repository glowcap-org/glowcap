// The Operations page under a finger.
//
// Every pane a reader holds is measured on the narrowest phone, where the pane
// names run on to a second row and each list stacks its actions under its
// rows. No control's touch size may reach over a neighbor, and no pane may
// widen the page.

import type { Browser } from "playwright";
import { fail } from "../support/fail.ts";
import { joinAs } from "../support/join.ts";
import { waitForFiniteAnimations } from "../support/animations.ts";
import { takeCapability } from "./capability_set.ts";
import { coveredNeighbors } from "./touch_targets.ts";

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
		for (let at = 0; at < panes; at += 1) {
			const pane = tab.locator("#opsNav a").nth(at);
			const name = (await pane.textContent() ?? "").trim();
			await pane.tap();
			await tab.locator("#opsNav a.here").filter({ hasText: name }).waitFor();
			await tab.locator(".ops-main .ops-section, .ops-main .well").first().waitFor();
			// The page is measured with its lists, never with their placeholders.
			await tab.locator(".ops-main .ops-loading-line").first().waitFor({ state: "detached" });
			await waitForFiniteAnimations(tab);
			for (const line of await coveredNeighbors(tab, "body")) found.push(`${name}: ${line}`);
			const wider = await tab.evaluate(() => document.documentElement.scrollWidth - innerWidth);
			if (wider > 1) found.push(`${name}: the page is ${wider}px wider than the phone`);
		}
		if (found.length > 0) fail(`the Operations page fails a finger on a phone:\n${found.join("\n")}`);
	} finally {
		await context.close();
	}
}
