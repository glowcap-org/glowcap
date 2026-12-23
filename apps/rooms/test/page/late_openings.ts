/// <reference lib="dom" />
// A room that takes a while to open, and a reader who starts typing meanwhile.
// Their words are newer than the press, so the page stays with them and the
// room waits in the sidebar. And two moves that go nowhere, which ask nothing:
// naming the room already open, and Back from an address edited in place.
import type { Page } from "playwright";
import { openedWhileTyping } from "../../lib/text/page.ts";
import { fail } from "../support/fail.ts";
import { SERVER } from "../support/paths.ts";

const REASON = ".standing-why input";

/** The room server the web front `web` runs. */
async function roomServer(web: number): Promise<number> {
	const entrypoint = SERVER.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
	const found = await new Deno.Command("pgrep", { args: ["-P", String(web), "-f", entrypoint] }).output();
	const pids = new TextDecoder().decode(found.stdout).trim().split(/\s+/).filter(Boolean).map(Number);
	if (pids.length !== 1) fail(`the web front runs ${pids.length} room servers`);
	return pids[0];
}

/** Starts and ends in the room "departures". */
export async function lateOpenings(tab: Page, web: number, inRoom: (room: string) => Promise<unknown>): Promise<void> {
	const asked = tab.locator("#settingsUnsavedKeep");
	const name = async (room: string) => {
		await tab.click("#newRoomBtn");
		await tab.fill("#newRoomInput", room);
		await tab.press("#newRoomInput", "Enter");
	};
	const server = await roomServer(web);
	Deno.kill(server, "SIGSTOP");
	try {
		await name("slow");
		await tab.click("#roomStanding");
		await tab.fill(REASON, "typed while it opened");
	} finally {
		Deno.kill(server, "SIGCONT");
	}
	await tab.getByText(openedWhileTyping).waitFor({ timeout: 20_000 })
		.catch(() => fail("a room that opened behind typed words did not say where it is"));
	await inRoom("departures").catch(() => fail("a room that opened late took the page from typed words"));
	if (await tab.inputValue(REASON) !== "typed while it opened") fail("a room that opened late dropped typed words");
	if (await asked.count() > 0) fail("a room that opened late asked about words it did not drop");

	await tab.keyboard.press("Escape");
	await name("departures");
	await tab.locator("#newRoomInput").waitFor({ state: "hidden" })
		.catch(() => fail("naming the open room left its field up"));
	if (await asked.count() > 0) fail("naming the open room asked about words it does not drop");

	await tab.evaluate(() => void (location.hash = "edited"));
	await tab.waitForFunction(() => history.state?.idx != null).catch(() => fail("an edited address was not counted"));
	await tab.evaluate(() => history.back());
	await tab.waitForFunction(() => location.hash === "")
		.catch(() => fail("back from an edited address of the same room was held"));
	if (await asked.count() > 0) fail("back to the room already open asked");
	await tab.evaluate(() => void (location.hash = "edited"));
	await tab.waitForFunction(() => location.hash === "#edited" && history.state?.idx != null);
	await tab.evaluate(() => history.go(-2));
	await asked.click().catch(() => fail("back past an edited address dropped typed words"));
	await tab.waitForFunction(() => location.hash === "#edited");

	await tab.click("#roomStanding");
	await tab.fill(REASON, "");
	await tab.keyboard.press("Escape");
	await tab.locator("#roomList").getByText("slow", { exact: true }).click();
	await inRoom("slow").catch(() => fail("a room that opened behind typed words is not in the sidebar"));
	await tab.locator("#roomList").getByText("departures", { exact: true }).click();
	await inRoom("departures");
}
