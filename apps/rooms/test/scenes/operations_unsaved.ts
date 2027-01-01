// Fields half typed on an Operations pane, over every way off that pane. Each
// asks the same question first. Staying keeps the words and the address, and
// closing Settings over the pane drops nothing, so it asks nothing.

import type { Page } from "playwright";
import { fail } from "../support/fail.ts";
import { footAboutYou } from "../../lib/text/rail.ts";
import { holdingsOpenRoomControls } from "../../lib/text/session_settings.ts";

const PORT = "#listenerOpt-clear-keyed-tcp-port";
const NAME = "#gatewayConnection-name";

async function at(tab: Page, path: string, step: string): Promise<void> {
	await tab.waitForFunction((want) => location.pathname === want, path, { timeout: 10_000 })
		.catch(() => fail(`${step} left the page at ${new URL(tab.url()).pathname}, not ${path}`));
}

async function answer(tab: Page, id: "Keep" | "Discard", step: string): Promise<void> {
	await tab.click(`#settingsUnsaved${id}`, { timeout: 10_000 })
		.catch(() => fail(`${step} did not ask over a half-typed field`));
	await tab.locator("#settingsUnsavedKeep").waitFor({ state: "detached" });
}

async function openSettings(tab: Page): Promise<void> {
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
}

async function closeSettings(tab: Page): Promise<void> {
	await tab.click("#settingsClose");
	await tab.waitForSelector("#settingsTitle", { state: "detached" })
		.catch(() => fail("Settings asked about a field on the page under it"));
}

/** Leave from the Operations page this stands on, and come back to it. */
export async function proveOperationsKeepsTypedFields(tab: Page): Promise<void> {
	// Wide enough that the sidebar's own ways out are on screen.
	const narrow = tab.viewportSize();
	await tab.setViewportSize({ width: 1280, height: 800 });
	await tab.click("#operatorOpsLink");
	await at(tab, "/ops/operator", "opening the directory pane");
	await tab.click("#listenersOpsLink");
	await at(tab, "/ops/admin-listeners", "opening the listeners pane");
	await tab.fill(PORT, "4821");
	const ways: [string, () => Promise<unknown>, string?][] = [
		["another pane", () => tab.click("#operatorOpsLink")],
		["Back", () => tab.evaluate(() => history.back())],
		["the front page link", () => tab.click(".wordmark-link")],
		["the directory on your own card", async () => {
			await tab.click("#standingBtn");
			await tab.getByText(footAboutYou, { exact: true }).click();
			await tab.click("#membercardDirectory");
		}, "#membercardClose"],
		["the directory on a room's card", async () => {
			await openSettings(tab);
			await tab.click("#holdingsTab");
			await tab.locator("#holdingsPanel").getByRole("button", { name: holdingsOpenRoomControls }).first().click();
			await tab.click("#convcardAboutTab");
			await tab.click("#convcardDir");
		}, "#convcardClose"],
		// Last, because a press anywhere else puts its panel away.
		["a new room", async () => {
			await tab.click("#newRoomBtn");
			await tab.fill("#newRoomInput", "elsewhere");
			await tab.press("#newRoomInput", "Enter");
		}],
	];
	for (const [way, leave, close] of ways) {
		await leave();
		await answer(tab, "Keep", way);
		await at(tab, "/ops/admin-listeners", `staying after ${way}`);
		if (await tab.inputValue(PORT) !== "4821") fail(`staying after ${way} lost the field`);
		if (close != null) {
			await tab.click(close);
			await tab.waitForSelector(close, { state: "detached" });
		}
	}
	if (await tab.inputValue("#newRoomInput") !== "elsewhere") fail("staying lost the room's name");
	await tab.press("#newRoomInput", "Escape");

	await openSettings(tab);
	await closeSettings(tab);
	await tab.click("#listenersOpsLink");
	if (await tab.locator("#settingsUnsavedKeep").count() !== 0) fail("the open pane's own link asked");
	if (await tab.inputValue(PORT) !== "4821") fail("closing Settings lost the field under it");

	// A second Back under the question is the same step asked for twice.
	await tab.evaluate(() => history.back());
	await tab.waitForSelector("#settingsUnsavedKeep");
	await tab.evaluate(() => history.back());
	await answer(tab, "Discard", "a second Back");
	await at(tab, "/ops/operator", "discarding after Back");

	// Leaving a room from its card moves no page here, so it asks about nothing
	// on this one. A room whose link is held can open its card over this page.
	await tab.click("#newRoomBtn");
	await tab.click(".newroom-private");
	await tab.fill("#newRoomInput", "passing");
	await tab.press("#newRoomInput", "Enter");
	await at(tab, "/room/passing", "opening a room");
	await openSettings(tab);
	await tab.click("#opsBtn");
	await tab.click("#listenersOpsLink");
	await at(tab, "/ops/admin-listeners", "returning to the listeners pane");
	await tab.fill(PORT, "4821");
	await openSettings(tab);
	await tab.click("#holdingsTab");
	await tab.locator("#holdingsPanel li", { hasText: "passing" })
		.getByRole("button", { name: holdingsOpenRoomControls }).click();
	await tab.click("#convcardAboutTab");
	await tab.click("#convcardLeaveAsk");
	await tab.click("#convcardLeave");
	const passing = tab.locator("#roomList li", { hasText: "passing" });
	await passing.waitFor({ state: "detached", timeout: 10_000 })
		.catch(() => fail("leaving a room from Operations was held by a field it does not drop"));
	await at(tab, "/ops/admin-listeners", "leaving a room from Operations");
	if (await tab.inputValue(PORT) !== "4821") fail("leaving a room from Operations lost the field");
	await tab.fill(PORT, "");

	await tab.click("#ircOpsLink");
	await at(tab, "/ops/irc", "opening the bridges pane");
	await tab.fill(NAME, "libera");
	await openSettings(tab);
	await tab.click("#opsBtn");
	await answer(tab, "Keep", "the Operations button in Settings");
	await closeSettings(tab);
	if (await tab.inputValue(NAME) !== "libera") fail("staying lost the connection's name");
	await tab.click("#operatorOpsLink");
	await answer(tab, "Discard", "leaving a new connection");
	await at(tab, "/ops/operator", "discarding a new connection");
	await tab.click("#ircOpsLink");
	await at(tab, "/ops/irc", "returning to the bridges pane");
	if (await tab.inputValue(NAME) !== "") fail("a discarded connection came back");

	// A room's card opened over a pane goes with that pane, as it does with a room.
	await openSettings(tab);
	await tab.click("#holdingsTab");
	await tab.locator("#holdingsPanel").getByRole("button", { name: holdingsOpenRoomControls }).first().click();
	await tab.waitForSelector("#convcardTitle");
	await tab.evaluate(() => history.back());
	await at(tab, "/ops/operator", "Back under a room's card");
	await tab.waitForSelector("#convcardTitle", { state: "detached" })
		.catch(() => fail("a room's card stayed open over another pane"));
	if (narrow !== null) await tab.setViewportSize(narrow);
}
