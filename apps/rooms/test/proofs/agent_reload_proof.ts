// The member who asked three bots keeps their turns through a reload of a
// browser workspace, which takes a new room seat. A different member who
// then takes the same nickname gets neither the answer nor the stop.
import { chromium, type Page } from "playwright";
import { liveWaitingOnOriginalAsker, liveWaitingOnYou } from "../../lib/text/live.ts";
import { say } from "../page/harness.ts";
import { control, startBot } from "../support/agent_bot.ts";
import { readAnnounced } from "../support/announce.ts";
import { reapOwned, stopOwned } from "../support/children.ts";
import { joinAs } from "../support/join.ts";
import { ROOT } from "../support/paths.ts";
import { roomLocator } from "../support/rooms_server.ts";
import { startSessionPeer } from "../support/session_peer.ts";
import { spawnWeb, webPort } from "../support/web_front.ts";

const room = "agent-reload";
const bots = ["scout", "ranger", "warden"] as const;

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
	const start = (port: number, legacy: boolean) =>
		spawnWeb({
			cwd: ROOT,
			env: {
				GLOWCAP_ROOMS_STATE: state + "/directory",
				GLOWCAP_ROOMS_HISTORY: "0",
				...(legacy ? { GLOWCAP_ROOMS_LISTEN: "" } : {}),
			},
			stdout: "piped",
			stderr: "inherit",
		}, port);
	// Keep the original browser's saved workspace and origin through a front
	// upgrade. The default gains a sealed door beside the native iroh door.
	const legacy = start(0, true);
	const port = await webPort(legacy);
	const previous = new URL(await roomLocator(port));
	if (!previous.hostname.endsWith(".iroh")) throw new Error("the legacy directory must announce iroh only");
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const asker = await joinAs(browser, port, "asker", { room });
	asker.setDefaultTimeout(15_000);
	await stopOwned(legacy);
	const front = start(port, false);
	await webPort(front);
	const announced = new URL(await roomLocator(port));
	const expected = previous.hostname.replace(/\.iroh$/, ".id");
	const doors = announced.searchParams.get("via")?.split("|").map((door) => new URL(door).hostname) ?? [];
	if (
		announced.hostname !== expected || !doors.includes(previous.hostname) ||
		!doors.includes(expected.replace(/\.id$/, ".noise-relay"))
	) {
		throw new Error("the upgraded directory must announce native iroh and sealed relay under the same key");
	}
	await asker.reload();
	await asker.locator("#line:not([disabled])").waitFor();
	// The first join creates the room, so the bots' sessions enter in turn.
	const homes: string[] = [];
	for (const bot of bots) {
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
		homes.push(home);
	}
	await Promise.all(homes.map((home) => startBot(home, home + "/bot-link")));

	for (const bot of bots) await asker.locator(`#members li:has-text("${bot}")`).waitFor();
	for (const bot of bots) {
		await say(asker, `@${bot} ask-color:`);
		await mine(asker, bot).waitFor();
	}

	await asker.reload();
	const [answered, stopped, left] = bots;
	await mine(asker, answered).click();
	await opened(asker).getByRole("button", { name: "blue", exact: true }).click();
	await asker.getByText("accept blue", { exact: true }).last().waitFor();
	await asker.keyboard.press("Escape");
	await mine(asker, stopped).click();
	await opened(asker).getByRole("button", { name: /^Stop:/ }).click();
	await opened(asker).getByText("Stopped", { exact: true }).waitFor();
	await asker.keyboard.press("Escape");
	await mine(asker, left).waitFor();

	// The nickname is free once its member is gone. Whoever takes it next is
	// a different member, and the turn still waits on the one who asked.
	const watcher = await joinAs(browser, port, "watcher", { room });
	watcher.setDefaultTimeout(15_000);
	await asker.context().close();
	await watcher.locator("#members li").filter({ hasText: "asker" }).filter({ hasText: "offline" }).waitFor();
	const other = await joinAs(browser, port, "asker", { room });
	other.setDefaultTimeout(15_000);
	await chip(other, left).press("Enter");
	const session = other.getByRole("dialog", { name: new RegExp("^" + left + " in ", "i") });
	await session.getByText(liveWaitingOnOriginalAsker, { exact: true }).waitFor();
	await session.getByRole("button", { name: /ask-color:/ }).click();
	await opened(other).getByText(liveWaitingOnOriginalAsker, { exact: true }).waitFor();
	for (const name of [/^(red|blue)$/, /^Stop:/]) {
		if (await other.getByRole("button", { name }).count() !== 0) {
			throw new Error("a different member under the asker's nickname was offered " + name);
		}
	}
	if (await other.getByText(liveWaitingOnYou, { exact: true }).count() !== 0) {
		throw new Error("the page told a different member under the asker's nickname the turn waits on them");
	}
	if (await mine(other, left).count() !== 0) {
		throw new Error("the room asked a different member under the asker's nickname to answer");
	}
	console.log(
		"After a reload the asker answers one bot and stops another. A different member under the same nickname gets neither.",
	);
} finally {
	await browser?.close();
	await reapOwned();
	await Deno.remove(state, { recursive: true });
}
