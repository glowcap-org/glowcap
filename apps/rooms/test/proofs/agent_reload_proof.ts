// The asker keeps their turns through a workspace reload and a lost browser
// connection. A different member taking the same nickname gets neither the
// answer nor the stop. Only the browser's sealed directory connection is cut.
import { type Browser, chromium, type Page, type Route } from "playwright";
import { liveWaitingOnOriginalAsker, liveWaitingOnYou } from "../../lib/text/live.ts";
import { fillSettled, keptItself, markKept, reachDirectoryOnCard, say } from "../scenes/harness.ts";
import { RelayWire } from "../scenes/shared_session_offline.ts";
import { control, startBot } from "../support/agent_bot.ts";
import { readAnnounced } from "../support/announce.ts";
import { reapOwned } from "../support/children.ts";
import { joinAs } from "../support/join.ts";
import { ROOT } from "../support/paths.ts";
import { roomLink } from "../support/private_room_page.ts";
import { roomLocator } from "../support/rooms_server.ts";
import { startSessionPeer } from "../support/session_peer.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { spawnWeb, webPort } from "../support/web_front.ts";

const room = "agent-reload";
const bot = "scout";
const reloadQuestion = "ask-color: across reload";
const disconnectQuestion = "ask-color: across a disconnect";
const nicknameQuestion = "ask-color: after a nickname handoff";

/** The room's own card for a turn that waits on this reader's answer. */
const mine = (page: Page, bot: string) =>
	page.getByRole("button", { name: new RegExp(bot + ".*opens the full record to answer", "i") });
const chip = (page: Page, bot: string) =>
	page.getByRole("button", { name: new RegExp(bot + ".*opens the session", "i") });
const opened = (page: Page) => page.getByRole("dialog").last();
const openedQuestion = (page: Page, question: string) =>
	opened(page).locator('.live-entry[data-form="asked"]').getByText(question);

/** No discovered directory or saved workspace can preempt the pasted address. */
async function coldWorkspace(browser: Browser, port: number, key: string) {
	const context = await browser.newContext();
	const page = await context.newPage();
	page.setDefaultTimeout(15_000);
	await page.route(`http://127.0.0.1:${port}/locator`, (route) => route.fulfill({ status: 404, body: "" }));
	const dials: string[] = [];
	page.on("websocket", (socket) => {
		const url = new URL(socket.url());
		if (url.pathname !== "/relay") return;
		if (url.searchParams.get("rendezvous") === key) dials.push("noise-relay");
		const target = url.searchParams.get("target");
		if (target != null && new URL(target).hostname === key + ".iroh") dials.push("iroh");
	});
	await page.goto(`http://127.0.0.1:${port}/`);
	await establishLocalSession(page);
	if (dials.length !== 0) throw new Error("the cold workspace reached the directory before an address was pasted");
	return { page, dials };
}

const state = await Deno.makeTempDir({ prefix: "rooms-agent-reload-" });
let browser: Awaited<ReturnType<typeof chromium.launch>> | undefined;
try {
	await Deno.mkdir(state + "/directory");
	const front = spawnWeb({
		cwd: ROOT,
		env: {
			GLOWCAP_ROOMS_STATE: state + "/directory",
			GLOWCAP_ROOMS_HISTORY: "0",
		},
		stdout: "piped",
		stderr: "inherit",
	});
	const port = await webPort(front);
	const announced = new URL(await roomLocator(port));
	const key = announced.hostname.replace(/\.id$/, "");
	const advertisedDoors = announced.searchParams.get("via")?.split("|") ?? [];
	const doors = advertisedDoors.map((door) => new URL(door).hostname);
	const iroh = advertisedDoors.find((door) => new URL(door).hostname === key + ".iroh");
	// The sealed relay door is named by the sealed name, which begins with the key.
	const sealed = doors.some((door) =>
		door.startsWith(key) && door.endsWith(".noise-relay") && door.length === 128 + ".noise-relay".length
	);
	if (!announced.hostname.endsWith(".id") || iroh == null || !sealed) {
		throw new Error("the default directory must announce native iroh and sealed relay under the same key");
	}
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const { page: asker, dials: warmDials } = await coldWorkspace(browser, port, key);
	// Keep a real same-key forwarded session alive before asking the Host for
	// the advertised identity route. It must acquire Noise before seating the
	// asker whose turn survives the reload below.
	await fillSettled(asker, "#joinAddressField", iroh);
	await fillSettled(asker, "#nick", "asker");
	await reachDirectoryOnCard(asker);
	await fillSettled(asker, "#room", "carrier-warmup");
	await asker.click("#joinBtn");
	await asker.locator("[data-sendable] #line").waitFor({ timeout: 60_000 });
	if (warmDials[0] !== "iroh" || warmDials.includes("noise-relay")) {
		throw new Error("the warm-session fixture did not establish explicit forwarded iroh: " + warmDials.join(", "));
	}
	const beforeIdentity = warmDials.length;
	await asker.click("#newRoomBtn");
	await asker.fill("#newRoomInput", room);
	await asker.press("#newRoomElsewhere", "Enter");
	await fillSettled(asker, "#joinAddressField", announced.href);
	if (await reachDirectoryOnCard(asker, room) === "question") await asker.click("#joinBtn");
	await asker.waitForFunction(
		(room) => {
			const line = document.querySelector<HTMLTextAreaElement>("#line");
			return document.getElementById("roomName")?.textContent?.trim() === room && line != null &&
				line.matches("[data-sendable] #line");
		},
		room,
		{ timeout: 60_000 },
	);
	const identityDials = warmDials.slice(beforeIdentity);
	if (identityDials[0] !== "noise-relay" || identityDials.includes("iroh")) {
		throw new Error(
			"the advertised directory reused forwarded iroh without acquiring Noise: " + warmDials.join(", "),
		);
	}

	const { page: bare, dials: bareDials } = await coldWorkspace(browser, port, key);
	await fillSettled(bare, "#joinAddressField", announced.href);
	await fillSettled(bare, "#nick", "directory-reader");
	await reachDirectoryOnCard(bare);
	await fillSettled(bare, "#room", room);
	await bare.click("#joinBtn");
	await bare.locator("[data-sendable] #line").waitFor({ timeout: 60_000 });
	if (bareDials[0] !== "noise-relay" || bareDials.includes("iroh")) {
		throw new Error("the cold pasted directory did not use Noise first: " + bareDials.join(", "));
	}
	await bare.context().close();
	const wire = new RelayWire();
	// Keep iroh forwarding available while interrupting the browser's Noise
	// connection. Install before the reload so the fixture owns that socket.
	await wire.install(asker, new RegExp(`/relay\\?rendezvous=${key}(?:&|$)`));
	// The first join creates the room before the bot's session enters it.
	{
		const home = state + "/" + bot;
		const session = home + "/session";
		await Deno.mkdir(session, { recursive: true });
		const peer = startSessionPeer(session, ["--local-control", "--relay-url=ws://127.0.0.1:" + port + "/relay"]);
		await readAnnounced(peer, { token: "ROOMS-SESSION-LISTENING", who: bot + " session" });
		await control(session, "join", {
			locator: ["http://127.0.0.1:" + port + "/locator"],
			room: [room],
			nick: [bot],
			"exact-nick": ["true"],
		});
		const { link } = await control(session, "access-issue", { label: [bot], rights: ["collaborator"] });
		await Deno.writeTextFile(home + "/bot-link", link, { mode: 0o600 });
		await startBot(home, home + "/bot-link");
	}
	await asker.locator(`#members li:has-text("${bot}")`).waitFor();
	await say(asker, `@${bot} ${reloadQuestion}`);
	await mine(asker, bot).waitFor();

	// A returning workspace can reach its held room while front discovery waits.
	const locatorUrl = `http://127.0.0.1:${port}/locator`;
	const discovery = Promise.withResolvers<void>();
	const holdLocator = async (route: Route) => {
		if (route.request().method() === "GET") await discovery.promise;
		await route.continue();
	};
	await asker.route(locatorUrl, holdLocator);
	try {
		await Promise.all([
			asker.waitForRequest((request) => request.url() === locatorUrl && request.method() === "GET"),
			asker.reload({ waitUntil: "domcontentloaded" }),
		]);
		await mine(asker, bot).click({ timeout: 4_000 });
	} finally {
		discovery.resolve();
		await asker.unrouteAll({ behavior: "wait" });
	}
	await openedQuestion(asker, reloadQuestion).waitFor();
	await opened(asker).getByRole("button", { name: "blue", exact: true }).click();
	await asker.getByText("accept blue", { exact: true }).last().waitFor();
	await asker.keyboard.press("Escape");
	// The room can show the answer before the composer chip stops offering
	// controls for that turn. Wait for it to offer the session again.
	await chip(asker, bot).waitFor();
	await say(asker, `@${bot} ${disconnectQuestion}`);
	await mine(asker, bot).click();
	await openedQuestion(asker, disconnectQuestion).waitFor();
	await opened(asker).getByRole("button", { name: "blue", exact: true }).waitFor();
	await opened(asker).getByRole("button", { name: /^Stop:/ }).waitFor();
	await asker.keyboard.press("Escape");
	await markKept(asker);
	const beforeCut = warmDials.length;
	const closed = wire.cut();
	try {
		if (!closed.some((socket) => new URL(socket).searchParams.get("rendezvous") === key)) {
			throw new Error("the outage did not cut the directory's Noise relay transport");
		}
		// Hold retries until the selected room connection is observably gone.
		// Require the room to notice its lost directory as well as the socket
		// closure, so an unrelated idle wire cannot satisfy the outage.
		await asker.locator("form:not([data-sendable]) #line").waitFor({ state: "attached", timeout: 30_000 });
		await asker.waitForFunction(
			() =>
				[...document.querySelectorAll("#roomList li")].some((row) =>
					(row.querySelector(".rwhere-how")?.textContent ?? "").trim() !== ""
				),
			undefined,
			{ timeout: 30_000 },
		);
	} finally {
		wire.restore();
	}
	await asker.locator("[data-sendable] #line").waitFor({ timeout: 90_000 });
	if (!await keptItself(asker)) throw new Error("the browser reloaded instead of recovering its connection");
	if (warmDials.slice(beforeCut).includes("iroh")) throw new Error("the browser fell back to forwarded iroh");
	await mine(asker, bot).click();
	await openedQuestion(asker, disconnectQuestion).waitFor();
	await opened(asker).getByRole("button", { name: /^Stop:/ }).click();
	await opened(asker).getByText("Stopped", { exact: true }).waitFor();
	await asker.keyboard.press("Escape");
	await chip(asker, bot).waitFor();
	await say(asker, `@${bot} ${nicknameQuestion}`);
	await mine(asker, bot).waitFor();

	// A fresh workspace gets this directory only from the exact shared link.
	// Hide front discovery, leaving its byte-forwarding service available, so
	// a connection opened at startup cannot mask how the pasted link is dialed.
	const shared = await roomLink(asker, "asker");
	const linked = new URL(shared);
	const linkedDoors = linked.searchParams.get("via")?.split("|").map((door) => new URL(door).hostname) ?? [];
	if (linked.hostname !== key + ".id" || !doors.every((door) => linkedDoors.includes(door))) {
		throw new Error("the shared room link must retain the directory's identity and both doors");
	}
	const { page: watcher, dials } = await coldWorkspace(browser, port, key);
	await fillSettled(watcher, "#joinAddressField", shared);
	await fillSettled(watcher, "#nick", "watcher");
	await watcher.click("#joinBtn");
	await watcher.locator("[data-sendable] #line").waitFor({ timeout: 60_000 });
	await watcher.locator(`#members li:has-text("${bot}")`).waitFor();
	if (dials[0] !== "noise-relay" || dials.includes("iroh")) {
		throw new Error(
			"the cold pasted room link did not acquire its directory through Noise first: " + dials.join(", "),
		);
	}

	// The nickname is free once its member is gone. Whoever takes it next is
	// a different member, and the turn still waits on the one who asked.
	await asker.context().close();
	await watcher.locator("#members li").filter({ hasText: "asker" }).filter({ hasText: "offline" }).waitFor();
	const other = await joinAs(browser, port, "asker", { room });
	other.setDefaultTimeout(15_000);
	await chip(other, bot).press("Enter");
	const session = other.getByRole("dialog", { name: new RegExp("^" + bot + " in ", "i") });
	await session.getByText(liveWaitingOnOriginalAsker, { exact: true }).waitFor();
	await session.getByRole("button", { name: new RegExp(nicknameQuestion) }).click();
	await opened(other).getByText(liveWaitingOnOriginalAsker, { exact: true }).waitFor();
	await opened(other).getByText("Waiting for the asker to reconnect.", { exact: true }).waitFor();
	for (const name of [/^(red|blue)$/, /^Stop:/]) {
		if (await other.getByRole("button", { name }).count() !== 0) {
			throw new Error("a different member under the asker's nickname was offered " + name);
		}
	}
	if (await other.getByText(liveWaitingOnYou, { exact: true }).count() !== 0) {
		throw new Error("the page told a different member under the asker's nickname the turn waits on them");
	}
	if (await mine(other, bot).count() !== 0) {
		throw new Error("the room asked a different member under the asker's nickname to answer");
	}
	console.log(
		"The asker answers after reload and stops after losing and recovering transport without reload. " +
			"Cold pasted directories and room links use Noise first; a warm same-key iroh session cannot replace it. " +
			"A different member under the same nickname gets neither.",
	);
} finally {
	await browser?.close();
	await reapOwned();
	await Deno.remove(state, { recursive: true });
}
