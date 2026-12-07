// The asker keeps their turns through a workspace reload and a lost browser
// connection. A different member taking the same nickname gets neither the
// answer nor the stop. Only the browser's wires are cut: the room and bot live.
import { chromium, type Page, type Route } from "playwright";
import { liveWaitingOnOriginalAsker, liveWaitingOnYou } from "../../lib/text/live.ts";
import { fillSettled, keptItself, markKept, say } from "../page/harness.ts";
import { RelayWire } from "../page/shared_session_offline.ts";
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

/** The room's own card for a turn that waits on this reader's answer. */
const mine = (page: Page, bot: string) =>
	page.getByRole("button", { name: new RegExp(bot + ".*opens the full record to answer", "i") });
const chip = (page: Page, bot: string) =>
	page.getByRole("button", { name: new RegExp(bot + ".*opens the session", "i") });
const opened = (page: Page) => page.getByRole("dialog").last();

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
	const doors = announced.searchParams.get("via")?.split("|").map((door) => new URL(door).hostname) ?? [];
	if (
		!announced.hostname.endsWith(".id") || !doors.includes(key + ".iroh") ||
		!doors.includes(key + ".noise-relay")
	) {
		throw new Error("the default directory must announce native iroh and sealed relay under the same key");
	}
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const asker = await joinAs(browser, port, "asker", { room });
	asker.setDefaultTimeout(15_000);
	const wire = new RelayWire();
	// Routing affects new sockets. Install before the reload below, so every
	// connection used by the subsequent outage is held by this fixture.
	await wire.install(asker);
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
	await say(asker, `@${bot} ask-color:`);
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
	await opened(asker).getByRole("button", { name: "blue", exact: true }).click();
	await asker.getByText("accept blue", { exact: true }).last().waitFor();
	await asker.keyboard.press("Escape");
	await say(asker, `@${bot} ask-color:`);
	await mine(asker, bot).click();
	await opened(asker).getByRole("button", { name: "blue", exact: true }).waitFor();
	await opened(asker).getByRole("button", { name: /^Stop:/ }).waitFor();
	await asker.keyboard.press("Escape");
	await markKept(asker);
	const closed = wire.cut();
	try {
		if (!closed.some((socket) => new URL(socket).searchParams.get("rendezvous") === key)) {
			throw new Error("the outage did not cut the directory's Noise relay transport");
		}
		// Hold retries until the selected room connection is observably gone.
		// Require the room to notice its lost directory as well as the socket
		// closure, so an unrelated idle wire cannot satisfy the outage.
		await asker.locator("#line[disabled]").waitFor({ state: "attached", timeout: 30_000 });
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
	await asker.locator("#line:not([disabled])").waitFor({ timeout: 90_000 });
	if (!await keptItself(asker)) throw new Error("the browser reloaded instead of recovering its connection");
	await mine(asker, bot).click();
	await opened(asker).getByRole("button", { name: /^Stop:/ }).click();
	await opened(asker).getByText("Stopped", { exact: true }).waitFor();
	await asker.keyboard.press("Escape");
	await say(asker, `@${bot} ask-color:`);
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
	const cold = await browser.newContext();
	const watcher = await cold.newPage();
	watcher.setDefaultTimeout(15_000);
	await watcher.route(locatorUrl, async (route) => {
		await route.fulfill({ response: await route.fetch(), status: 404, body: "" });
	});
	const dials: string[] = [];
	await watcher.routeWebSocket(/\/relay/, (socket) => {
		const url = new URL(socket.url());
		if (url.searchParams.get("rendezvous") === key) dials.push("noise-relay");
		const target = url.searchParams.get("target");
		if (target != null && new URL(target).hostname === key + ".iroh") dials.push("iroh");
		socket.connectToServer();
	});
	await watcher.goto(`http://127.0.0.1:${port}/`);
	await establishLocalSession(watcher);
	if (dials.length !== 0) throw new Error("the cold workspace reached the directory before the room link was pasted");
	await fillSettled(watcher, "#joinAddressField", shared);
	await fillSettled(watcher, "#nick", "watcher");
	await watcher.click("#joinBtn");
	await watcher.locator("#line:not([disabled])").waitFor({ timeout: 60_000 });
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
	await session.getByRole("button", { name: /ask-color:/ }).last().click();
	await opened(other).getByText(liveWaitingOnOriginalAsker, { exact: true }).waitFor();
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
			"A cold pasted room link uses Noise first. A different member under the same nickname gets neither.",
	);
} finally {
	await browser?.close();
	await reapOwned();
	await Deno.remove(state, { recursive: true });
}
