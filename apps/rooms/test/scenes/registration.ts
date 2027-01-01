// A managed public name is a capability registration, not an immortal room.

import type { Page } from "playwright";
import { fail } from "../support/fail.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import { composerJoin } from "../../lib/text/controls.ts";
import { footReleasedName } from "../../lib/text/rail.ts";
import { roomNameReleaseSay } from "../../lib/text/room_authority.ts";
import { activeComposer, say, waitForPostedLine } from "./harness.ts";

export async function run(tab: Page): Promise<void> {
	if (new URL(tab.url()).pathname.startsWith("/ops")) await tab.click(".wordmark-link");
	await tab.click("#newRoomBtn");
	await tab.fill("#newRoomInput", "registration-proof");
	await tab.press("#newRoomInput", "Enter");
	await namedRoomRow(tab, "registration-proof", true).waitFor({ timeout: 15_000 });
	// The room can be selected and managed while the seat is still joining.
	await activeComposer(tab).waitFor();
	await openCapabilities(tab);
	await tab.click("#convcardUnregisterAsk");
	const confirmation = tab.getByRole("group", { name: "Release the registered name #registration-proof" });
	const copy = (await confirmation.textContent()) ?? "";
	if (!copy.includes(roomNameReleaseSay)) {
		fail(`room unregistration did not explain its authority and membership boundary: ${copy}`);
	}
	if (await tab.locator("#convcardUnregisterAsk").count() !== 0) {
		fail("room unregistration confirmation did not replace the action being confirmed");
	}
	await confirmation.getByRole("button", { name: "Release registered name" }).click();
	await tab.locator("#convcardRoomAccessStanding", { hasText: "Private" }).waitFor();
	await confirmation.waitFor({ state: "detached" });
	if (await tab.locator("#convcardManager, #convcardRoomLink").count() !== 2) {
		fail("releasing a public name discarded independent room authority");
	}
	await tab.click("#convcardClose");

	const text = "Still here after releasing the name";
	await say(tab, text);
	await waitForPostedLine(tab, text);

	await openCapabilities(tab);
	await tab.locator("#convcardRoomPolicy").click();
	await tab.waitForSelector("#convcardUnregisterAsk");
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#convcardTitle", { state: "detached" });
	await asksForName(tab);
}

/** A reader who gave their name back is asked for one where they join, over the
 * page they are on. Putting the question away leaves nothing waiting. */
async function asksForName(tab: Page): Promise<void> {
	const where = new URLSearchParams(new URL(tab.url()).hash.slice(1)).get("dir") ?? "your home directory";
	const release = tab.getByRole("menuitem").filter({ hasText: ` on ${where}` }).filter({ hasText: /^Release / });
	const releaseName = async () => {
		await tab.click("#standingBtn");
		const [, name = ""] = (await release.textContent())?.match(/^Release (.+) on /) ?? [];
		await release.click();
		await tab.getByText(footReleasedName(name, where)).waitFor({ timeout: 15_000 })
			.catch(() => fail("the reader's name was not given back"));
		return name;
	};
	const name = await releaseName();
	// The rooms stay open to watch, so each offers Join, then and on a page
	// opened again, and never a message box whose posts would be refused.
	const press = tab.locator("#roomReconnect:enabled").getByText(composerJoin, { exact: true });
	const offersJoin = async (when: string) => {
		await press.waitFor({ timeout: 15_000 })
			.catch(() => fail(`a room joined under a name given back does not offer Join ${when}`));
		await tab.waitForTimeout(2_000);
		if (!await press.isVisible()) fail(`a room with no name to join under stopped offering Join ${when}`);
	};
	await offersJoin("once the name is released");
	await namedRoomRow(tab, "lobby").click();
	await namedRoomRow(tab, "registration-proof").click();
	await offersJoin("after another room was open");
	await press.click();
	await tab.waitForSelector("#nameAskNick", { timeout: 15_000 })
		.catch(() => fail("Join in a room did not ask for the missing name"));
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#nameAskNick", { state: "detached" });
	await press.click();
	await tab.fill("#nameAskNick", name);
	await tab.click("#nameAskTake");
	await activeComposer(tab).waitFor();
	await releaseName();
	await tab.reload();
	await offersJoin("after a refresh");
	const room = "after-a-name";
	const join = async () => {
		await tab.click("#newRoomBtn");
		await tab.fill("#newRoomInput", room);
		await tab.press("#newRoomInput", "Enter");
		await tab.waitForSelector("#nameAskNick", { timeout: 15_000 })
			.catch(() => fail("joining with no name did not ask for one"));
		await tab.waitForFunction(() => document.activeElement?.id === "nameAskNick", undefined, { timeout: 5_000 })
			.catch(() => fail("the name dialog did not open on its field"));
	};
	const before = tab.url();
	await join();
	if (tab.url() !== before) fail("asking for a name moved the reader off their page");
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#nameAskNick", { state: "detached" });
	if (await namedRoomRow(tab, room).count() !== 0) fail("a join its reader put away left a room behind");
	if (await tab.locator(".sidebar [aria-busy=true]").count() !== 0) fail("a join its reader put away still waits");
	await tab.waitForSelector("#newRoomInput", { state: "hidden" }).catch(() => tab.keyboard.press("Escape"));
	await join();
	await tab.fill("#nameAskNick", name);
	await tab.click("#nameAskTake");
	await namedRoomRow(tab, room, true).waitFor({ timeout: 15_000 })
		.catch(() => fail("the join did not go on once its reader had a name"));
	await tab.waitForSelector("#nameAskNick", { state: "detached" });
	const text = "Here with a name again";
	await say(tab, text);
	await waitForPostedLine(tab, text);
	// The name joins them again to the rooms they had joined under the last one.
	await namedRoomRow(tab, "registration-proof").click();
	await activeComposer(tab).waitFor();
}

async function openCapabilities(tab: Page): Promise<void> {
	await tab.click("#roomAbout");
	await tab.click("#convcardCapabilitiesTab");
	await tab.waitForSelector("#convcardManager");
}
