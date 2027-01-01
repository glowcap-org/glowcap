/// <reference lib="dom" />
// A room that takes a while to open, and a reader who starts typing meanwhile.
// Their words are newer than the press, so the page stays with them and the
// room waits in the sidebar. And two moves that go nowhere, which ask nothing:
// naming the room already open, and Back from an address edited in place.
// Last, a command that moves the page asks like any other move, and a room in
// the sidebar opens at the first press with the new-room field up. Back to the
// front page takes the room's card with the room.
import type { Page } from "playwright";
import { openedWhileTyping, unsavedAwayLead } from "../../lib/text/page.ts";
import { fail } from "../support/fail.ts";
import { SERVER } from "../support/paths.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { confirmRoomDeletion, waitForPostedLine } from "./harness.ts";

const REASON = ".standing-why input";

/** The room server the web front `web` runs. */
async function roomServer(web: number): Promise<number> {
	const entrypoint = SERVER.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
	const found = await new Deno.Command("pgrep", { args: ["-P", String(web), "-f", entrypoint] }).output();
	const pids = new TextDecoder().decode(found.stdout).trim().split(/\s+/).filter(Boolean).map(Number);
	if (pids.length !== 1) fail(`the web front runs ${pids.length} room servers`);
	return pids[0];
}

/** The front page a reader went to is still the front after a reload, though
 * the session comes back holding `room`. */
export async function reloadedAtFront(tab: Page, room: string): Promise<void> {
	await tab.waitForSelector("#joinForm");
	await tab.reload();
	await tab.locator("#roomList").getByText(room, { exact: true }).waitFor();
	await tab.waitForTimeout(500);
	if (!await tab.locator("#joinForm").isVisible()) fail("a reload of the front page opened the last room under it");
	const at = await tab.evaluate(() => location.pathname);
	if (at !== "/") fail(`a reload of the front page moved it to ${at}`);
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
	// A name half typed in the sidebar is about no conversation, so it stays
	// over a room that opens late and over Back.
	const halfTyped = async (when: string) => {
		await tab.waitForTimeout(300);
		if (await tab.inputValue("#newRoomInput") !== "half typed") fail(`${when} dropped a half-typed room name`);
	};
	Deno.kill(server, "SIGSTOP");
	try {
		await name("behind");
		await tab.click("#newRoomBtn");
		await tab.fill("#newRoomInput", "half typed");
	} finally {
		Deno.kill(server, "SIGCONT");
	}
	await inRoom("behind");
	await halfTyped("a room that opened late");
	await tab.evaluate(() => history.back());
	await inRoom("departures");
	await halfTyped("Back");
	await tab.press("#newRoomInput", "Escape");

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

	// A phone's header has no room for the menu, and turning back finds its words.
	const { width, height } = tab.viewportSize() ?? fail("the tab has no size");
	await tab.setViewportSize({ width: 390, height });
	await tab.locator("#roomStanding").waitFor({ state: "detached" });
	await tab.setViewportSize({ width, height });
	await tab.locator("#roomStanding").waitFor();
	if (await tab.locator(REASON).count() > 0) fail("a wider window opened the standing menu by itself");
	await tab.click("#roomStanding");
	if (await tab.inputValue(REASON) !== "typed while it opened") fail("a narrower window dropped an away reason");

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

	await tab.fill(REASON, "");
	await tab.keyboard.press("Escape");
	await tab.locator("#roomList").getByText("slow", { exact: true }).click();
	await inRoom("slow").catch(() => fail("a room that opened behind typed words is not in the sidebar"));
	await tab.locator("#roomList").getByText("departures", { exact: true }).click();
	await inRoom("departures");

	// Back to a room that has to open again. The address goes first, and comes
	// back to the room the page keeps, whether the words are in the message
	// field or the header.
	const row = (room: string) => tab.locator("#roomList li").filter({ has: tab.getByText(room, { exact: true }) });
	const message = "typed to the room on screen";
	await tab.locator("#roomList").getByText("slow", { exact: true }).click();
	await inRoom("slow");
	const opened = await tab.evaluate(() => history.state.idx as number);
	await tab.locator("#roomList").getByText("departures", { exact: true }).click();
	await inRoom("departures");
	await row("slow").locator(".room-leave").click();
	// Nobody else is in it, so the page turns to it and its card asks first.
	await confirmRoomDeletion(tab, "slow");
	await row("slow").waitFor({ state: "detached" });
	await tab.locator("#roomList").getByText("departures", { exact: true }).click();
	await inRoom("departures");
	Deno.kill(server, "SIGSTOP");
	try {
		await tab.evaluate((at) => history.go(at - history.state.idx), opened);
		await tab.waitForFunction(() => location.pathname.endsWith("/room/slow"));
		await tab.fill("#line", message);
	} finally {
		Deno.kill(server, "SIGCONT");
	}
	await tab.waitForFunction(() => location.pathname.endsWith("/room/departures"), undefined, { timeout: 20_000 })
		.catch(() => fail("the page kept its room under the address of the one that opened late"));
	await inRoom("departures").catch(() => fail("a room that opened late took the page from a typed message"));
	if (await tab.inputValue("#line") !== message) fail("a room that opened late dropped a typed message");
	await tab.fill("#line", "");

	// The open room's own row leaves by its card, which asks about the header.
	await tab.click("#roomStanding");
	await tab.fill(REASON, "typed before leaving");
	await tab.keyboard.press("Escape");
	await row("departures").locator(".room-leave").click();
	await tab.click("#convcardLeave").catch(() => fail("a sidebar row left the open room over typed words unasked"));
	await asked.click().catch(() => fail("leaving the open room dropped typed words unasked"));
	await asked.waitFor({ state: "detached" });
	if (await tab.locator(REASON).count() > 0) fail("the header's menu opened over the card that asked");
	await tab.click("#convcardLeaveStay");
	await tab.keyboard.press("Escape");
	await tab.locator("dialog[open]").first().waitFor({ state: "detached" });
	await inRoom("departures").catch(() => fail("keeping typed words left the room"));
	await tab.locator(REASON).or(tab.locator("#roomStanding")).first().waitFor();
	if (await tab.locator(REASON).count() === 0) await tab.click("#roomStanding");

	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#line");
	const say = async (line: string) => {
		await tab.fill("#line", line);
		await tab.press("#line", "Enter");
	};
	await say("see[^1]\n\n[^1]: the note");
	// A line still landing can move its link from under a press. And the composer
	// holds one command behind a line still sending, and refuses a second. Two
	// follow here.
	await waitForPostedLine(tab, "the note");
	await tab.locator(".markdown-footnote-ref a").last().click();
	if (!await tab.evaluate(() => document.activeElement?.matches(".markdown-footnote"))) {
		fail("a footnote's number did not go to its note");
	}
	await inRoom("departures").catch(() => fail("a footnote's number left the room"));

	await say("/join departures");
	await tab.waitForFunction(() => (document.querySelector("#line") as HTMLInputElement).value === "");
	if (await asked.count() > 0) fail("/join asked about words over the room already open");
	for (const leave of ["/leave", "/quit"]) {
		await say(leave);
		await tab.locator("dialog[open]").first().waitFor().catch(() => fail(`${leave} dropped typed words unasked`));
		// The first Escape can answer the card's own question about leaving.
		for (let left = 2; left > 0 && await tab.locator("dialog[open]").count() > 0; left -= 1) {
			await tab.keyboard.press("Escape");
			await tab.locator("dialog[open]").first().waitFor({ state: "detached", timeout: 2_000 }).catch(() => {});
		}
		if (await tab.locator("dialog[open]").count() > 0) fail(`the card ${leave} opened did not close`);
		await inRoom("departures").catch(() => fail(`${leave} left before its card was answered`));
	}

	const command = "/join arrivals";
	await say(command);
	await tab.getByText(unsavedAwayLead).waitFor().catch(async () =>
		fail(
			`/join did not say what it would drop: ${await tab.evaluate(() =>
				[
					location.pathname,
					(document.querySelector("#line") as HTMLInputElement | null)?.value,
					...[...document.querySelectorAll("dialog[open], [role=listbox]")].map((d) => d.textContent),
				].join(" | ")
			)}`,
		)
	);
	await asked.click();
	await asked.waitFor({ state: "detached" });
	await inRoom("departures").catch(() => fail("keeping an away reason let /join move the page"));
	if (await tab.inputValue("#line") !== command) fail("keeping an away reason lost the command");
	if (await tab.inputValue(REASON) !== "typed before leaving") fail("keeping an away reason did not show it");
	await tab.keyboard.press("Escape");
	await tab.press("#line", "Enter");
	await tab.click("#settingsUnsavedDiscard");
	await inRoom("arrivals").catch(() => fail("/join did not go once its question was answered"));

	await tab.click("#newRoomBtn");
	await tab.locator("#roomList").getByText("departures", { exact: true }).click({ delay: 90 });
	await inRoom("departures").catch(() => fail("a press on a room only closed the new-room field"));
	await tab.locator("#newRoomInput").waitFor({ state: "hidden" });

	await tab.click(".wordmark-link");
	await tab.waitForFunction(() => location.pathname === "/");
	await tab.locator("#roomList").getByText("departures", { exact: true }).click();
	await inRoom("departures");
	await tab.click("#roomAbout");
	await tab.waitForSelector("#convcardClose");
	await tab.evaluate(() => history.back());
	await tab.waitForFunction(() => location.pathname === "/");
	await tab.locator("dialog[open]").waitFor({ state: "detached", timeout: 5_000 })
		.catch(() => fail("back to the front page left the room's card open"));
	await tab.evaluate(() => history.forward());
	await inRoom("departures");
	await startingAtFront(tab);
	await inRoom("departures");
}

/** A tab that starts at the front. With no room yet, Back to that front stays
 * there over a reload. With "departures" already open, it is a step of its own. */
async function startingAtFront(tab: Page): Promise<void> {
	const front = new URL("/", tab.url()).href;
	const browser = tab.context().browser() ?? fail("the proof's page has no browser");
	const context = await browser.newContext();
	const fresh = await context.newPage();
	await fresh.goto(front);
	await establishLocalSession(fresh);
	await fresh.fill("#room", "hangar");
	await fresh.fill("#nick", "wren");
	await fresh.click("#joinBtn");
	await fresh.waitForFunction(() => location.pathname === "/room/hangar");
	await fresh.evaluate(() => history.back());
	await reloadedAtFront(fresh, "hangar");
	await context.close();

	await tab.goto(front);
	await tab.waitForFunction(() => location.pathname === "/room/departures")
		.catch(() => fail(`a room reopened at the front kept the address ${new URL(tab.url()).pathname}`));
	await tab.locator("#roomList").getByText("arrivals", { exact: true }).click();
	await tab.waitForFunction(() => location.pathname === "/room/arrivals");
	await tab.evaluate(() => history.back());
}
