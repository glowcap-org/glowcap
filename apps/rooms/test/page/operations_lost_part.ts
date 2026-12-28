// A pane whose download fails says so in the page's own words, and trying
// again fetches it without a reload.

/// <reference lib="dom" />

import type { Page } from "playwright";
import { partNotLoaded, partTryAgain } from "../../lib/text/page.ts";
import { fail } from "../support/fail.ts";

/** Opens the pane `link` leads to while the chunk `part` names cannot be
 * fetched, then lets it through and tries again. `arrived` is drawn only by
 * the pane. */
export async function proveLostPartAskedAgain(tab: Page, part: RegExp, link: string, arrived: string): Promise<void> {
	let lost = true;
	let fetched = 0;
	await tab.route(part, (route) => {
		fetched += 1;
		return lost ? route.abort() : route.continue();
	});
	await tab.click(link);
	const card = tab.locator(".crash", { hasText: partNotLoaded });
	await card.waitFor({ timeout: 10_000 }).catch(() => fail(`the page did not say ${link}'s pane failed to load`));
	lost = false;
	const before = fetched;
	await card.getByRole("button", { name: partTryAgain }).click();
	await tab.waitForSelector(arrived, { timeout: 10_000 })
		.catch(() => fail(`trying ${link}'s pane again did not draw it`));
	if (fetched <= before) fail(`trying ${link}'s pane again fetched nothing`);
	await tab.unroute(part);
}
