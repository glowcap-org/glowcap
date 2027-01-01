import { spawnWeb, webPort } from "../support/web_front.ts";
// A local browser session shared from one Rooms page and attached from another.
//
// Two origins matter here. The hosting tab files its WebRTC answering inbox on
// the directory that served it, while the attaching tab begins on another
// directory and must follow the signaling-directory hint in the hosted
// sturdyref. A standalone session peer cannot exercise any of those acts.

import { type Browser, type BrowserContext, chromium, type Page } from "playwright";
import { reapOwned } from "../support/children.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { fail } from "../support/fail.ts";
import { ROOMS_FAILURES } from "../../lib/generated/failure_data.ts";
import { reachDirectoryOnCard } from "../scenes/harness.ts";
import { waitForHttp } from "../support/rooms_server.ts";
import {
	attachRefused,
	attachThroughSettings,
	reattachThroughSettings,
	shareThroughSettings,
} from "../scenes/session_attach.ts";

const ROOT = new URL("../../../../", import.meta.url).pathname;

async function serveRooms(): Promise<number> {
	const front = spawnWeb({
		args: ["--transport=iroh"],
		cwd: ROOT,
		stdout: "piped",
		stderr: "inherit",
	});
	return await webPort(front);
}

async function pageAt(browser: Browser, port: number, label: string): Promise<{ context: BrowserContext; page: Page }> {
	const context = await browser.newContext();
	const page = await context.newPage();
	page.on("pageerror", (error) => console.error(`  [${label} page error]`, error.message));
	page.on("console", (message) => {
		if (message.type() === "error" || message.type() === "warning") {
			console.error(`  [${label} console.${message.type()}]`, message.text());
		}
	});
	await page.goto(`http://127.0.0.1:${port}/?dm=webrtc`);
	await establishLocalSession(page);
	return { context, page };
}

async function joinHome(page: Page): Promise<void> {
	await page.fill("#nick", "hosted-member");
	await reachDirectoryOnCard(page);
	await page.fill("#room", "hosted-room");
	await page.click("#joinBtn");
	await page.waitForSelector("[data-sendable] #line", { timeout: 60_000 });
}

/** A fresh browser on the other Rooms page opens the shared session. */
async function opensShared(browser: Browser, port: number, link: string, when: string): Promise<void> {
	const view = await pageAt(browser, port, when);
	await attachThroughSettings(view.page, link, `a fresh view ${when}`);
	await view.page.locator("#roomList").getByText("hosted-room", { exact: true }).waitFor({ timeout: 60_000 })
		.catch(() => fail(`a fresh view ${when} did not show the shared room`));
	await view.context.close();
}

/** The browser that keeps the session has nothing to attach to, so its own link
 * is refused where it was pasted and the page stays as it was. */
async function refusesOwnLink(page: Page, link: string): Promise<void> {
	const said = await attachRefused(page, link);
	if (!said.includes(ROOMS_FAILURES["session-is-own"].summary)) {
		fail(`the browser's own link was answered with: ${said}`);
	}
	if (await page.inputValue("#sharedSessionCapability") !== link) fail("a refused link left its field");
}

const deadline = setTimeout(() => fail("cross-directory hosted session scenario timed out after 180s"), 180_000);

const hostHttp = await serveRooms();
const attachingHttp = await serveRooms();

let browser: Browser | null = null;
try {
	await Promise.all([waitForHttp(hostHttp), waitForHttp(attachingHttp)]);
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const host = await pageAt(browser, hostHttp, "host");
	const link = await shareThroughSettings(host.page, ["Administrator"]);
	await host.page.click("#settingsClose");

	const attaching = await pageAt(browser, attachingHttp, "attaching");
	await attachThroughSettings(attaching.page, link, "a different Rooms page");
	await reattachThroughSettings(attaching.page, link, "the attached browser");
	// The first view attaches while the host has no chosen nickname or room.
	// Replacing its signaling name must preserve this view and serve fresh dials.
	await joinHome(host.page);
	await attaching.page.locator("#roomList").getByText("hosted-room", { exact: true }).waitFor({ timeout: 60_000 })
		.catch(() => fail("the attached page did not project the hosted room"));

	await opensShared(browser, attachingHttp, link, "after the hosting nickname changed");
	await host.page.reload({ waitUntil: "domcontentloaded" });
	await host.page.waitForSelector("[data-sendable] #line", { timeout: 60_000 });
	await opensShared(browser, attachingHttp, link, "after the hosting page reloaded");

	console.log("PASS: a shared session opened from another Rooms page before a room, after one, and after a reload");
	await attaching.context.close();
	await refusesOwnLink(host.page, link);
	await host.context.close();
} finally {
	clearTimeout(deadline);
	await browser?.close().catch(() => {});
	await reapOwned();
}

Deno.exit(0);
