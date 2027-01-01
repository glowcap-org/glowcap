// Driving rooms tabs through the visualizer lifecycle proof: bringing a
// conversation up from the rail, and ending one from its card.

import type { Page } from "playwright";
import { confirmLeave } from "../scenes/harness.ts";

/** Bring a conversation up from the rail. Leaving a room puts the join card
 * back, which can take the rail with it, so the rail is asked for first. */
export async function openConv(tab: Page, open: string): Promise<void> {
	const row = tab.locator(open).first();
	if (!await row.isVisible()) await tab.locator("#roomsRailToggle").click();
	await row.waitFor({ state: "visible", timeout: 20_000 });
	await row.click();
}

/** Switch to a conversation, then end it from its card. */
export async function endConversation(tab: Page, open: string): Promise<void> {
	await openConv(tab, open);
	await confirmLeave(tab);
}
