// A managed public name is a capability registration, not an immortal room.

import type { Page } from "playwright";
import { fail } from "../support/fail.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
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
	await tab.getByRole("button", { name: "Change room access" }).click();
	await tab.waitForSelector("#convcardUnregisterAsk");
	await tab.keyboard.press("Escape");
}

async function openCapabilities(tab: Page): Promise<void> {
	await tab.click("#roomAbout");
	await tab.click("#convcardCapabilitiesTab");
	await tab.waitForSelector("#convcardManager");
}
