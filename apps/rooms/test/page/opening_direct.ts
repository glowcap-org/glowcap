// A direct line on its way has a row in the sidebar from the press, in the place
// its own row will take, and the reader can stop it there.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { rowOpeningStatus, rowStopOpening } from "../../lib/text/conversation.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

export async function openingDirect(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
) {
	const open = (peer: string | null) => page.evaluate((peer) => notices.openDirect(peer), peer);
	const names = () => page.locator("#dmList .rname").allTextContents();
	const pending = page.locator("#dmList .room-pending");
	await show({ late: "direct" });
	for (const [peer, order] of [["al", "al,cy"], ["dee", "cy,dee"]] as const) {
		await open(peer);
		await pending.waitFor({ timeout: 1000 })
			.catch((error) => fail(`opening a direct message drew no row: ${error}`));
		const drawn = (await names()).join();
		if (drawn !== order) fail(`the row for ${peer} stands out of its order: ${drawn}`);
		const said = await pending.locator(".rwhere-status").textContent();
		if (said !== rowOpeningStatus) fail(`the row for ${peer} says ${said}`);
	}
	await pending.getByRole("button", { name: rowStopOpening("dee"), exact: true }).click({ timeout: 1000 });
	await pending.waitFor({ state: "detached" });
	if (await page.evaluate(() => notices.stopped) !== 1) fail("stopping an opening from its row did not stop it");
	// Someone with a row already has their place in the list.
	await open("cy");
	await page.waitForTimeout(100);
	if (await pending.count() > 0) fail("a person already in the list was given a second row");
	await open(null);
	await show({ late: null });
}
