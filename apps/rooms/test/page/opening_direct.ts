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
		await pending.getByText(rowOpeningStatus, { exact: true }).waitFor({ state: "attached", timeout: 1000 })
			.catch((error) => fail(`the row for ${peer} does not say it is opening: ${error}`));
	}
	// The row under it slides up, so the press's second click meets another's close.
	await pending.getByRole("button", { name: rowStopOpening("dee"), exact: true }).dblclick({ timeout: 1000 });
	await pending.waitFor({ state: "detached" });
	if (await page.evaluate(() => notices.stopped) !== 1) fail("stopping an opening from its row did not stop it");
	await closesNothing(page, "a line with no row");
	// Someone whose line is not open waits, and is stopped, on the row they have.
	await open("cy");
	await pending.getByText(rowOpeningStatus, { exact: true }).waitFor({ state: "attached", timeout: 1000 })
		.catch((error) => fail(`opening a listed line said nothing on its row: ${error}`));
	if ((await names()).join() !== "cy") fail("a person already in the list was given a second row");
	await pending.getByRole("button", { name: rowStopOpening("cy"), exact: true }).dblclick({ timeout: 1000 });
	await pending.waitFor({ state: "detached" });
	if (await page.evaluate(() => notices.stopped) !== 2) fail("stopping a listed line's opening did not stop it");
	await closesNothing(page, "a listed line");
	await open("cy");
	await pending.getByRole("button", { name: rowStopOpening("cy"), exact: true }).press("Enter");
	await pending.waitFor({ state: "detached" });
	if (!await page.evaluate(() => document.activeElement?.matches("#dmList .dm-open"))) {
		fail("stopping an opening from the keyboard lost the reader's place");
	}
	// The same name on another directory is somebody else, who has no row yet.
	await page.evaluate(() => notices.openDirect("cy", "elsewhere"));
	await pending.waitFor({ timeout: 1000 })
		.catch((error) => fail(`opening a namesake on another directory drew no row: ${error}`));
	await open(null);
	await show({ late: null });
}

/** A close under way says so on its button, so none does. */
async function closesNothing(page: Page, what: string) {
	if (await page.locator("#dmList .room-leave[aria-busy], #dmList .room-leave[aria-disabled]").count() > 0) {
		fail(`pressing Stop twice on ${what} also closed a conversation`);
	}
}
