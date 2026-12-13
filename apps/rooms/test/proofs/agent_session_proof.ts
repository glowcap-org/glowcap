// An agent session through the shipped browser page and a real bot attached
// to a real Rooms session. Only the agent adapter is scripted.
import { type Browser, chromium, errors, type Page, type Route } from "playwright";
import { Buffer } from "node:buffer";
import {
	liveOpenedFallback,
	liveProgressWords,
	liveSessionsLabel,
	liveThreadStatusWords,
} from "../../lib/text/live.ts";
import { liveSharedSettings } from "../../lib/text/live_opened.ts";
import { logActLine } from "../../lib/text/log.ts";
import { liveLoading, liveOpenedLoadFailed } from "../../lib/text/live_parts.ts";
import { partTryAgain } from "../../lib/text/page.ts";
import { nonEphemeralPort } from "../../../../bindings/ts/test/ports.ts";
import { confirmTitleLeave, keptItself, markKept, openDmTo, say } from "../page/harness.ts";
import { readAnnounced } from "../support/announce.ts";
import { control, startBot } from "../support/agent_bot.ts";
import { reapOwned } from "../support/children.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import { joinAs } from "../support/join.ts";
import { ROOT, SERVER } from "../support/paths.ts";
import { roomPortOf } from "../support/rooms_server.ts";
import { startSessionPeer } from "../support/session_peer.ts";
import { spawnWeb, webPort } from "../support/web_front.ts";

const room = "agent-proof";

async function botRoom(session: string) {
	const status = await control(session, "status", {});
	const row = status.workspace.conversations.find((row: { name?: string }) => row.name === room);
	if (row == null) throw new Error("the bot's room is absent");
	return { id: row.id, seat: row.seat == null ? null : JSON.stringify(row.seat) };
}

async function restartOnlyRoomServer(front: Deno.ChildProcess) {
	const entrypoint = SERVER.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
	const result = await new Deno.Command("pkill", {
		args: ["-P", String(front.pid), "-f", entrypoint],
	}).output();
	if (!result.success) throw new Error("could not stop the web front's room server child");
}

async function waitForNewSeat(session: string, before: Awaited<ReturnType<typeof botRoom>>) {
	const deadline = performance.now() + 45_000;
	while (performance.now() < deadline) {
		const current = await botRoom(session);
		if (current.id !== before.id) throw new Error("the bot's room conversation was replaced");
		if (current.seat != null && current.seat !== before.seat) return;
		await new Promise((resolve) => setTimeout(resolve, 100));
	}
	throw new Error("the bot's room membership did not reseat");
}

async function joinHostedReader(
	browser: Browser,
	port: number,
	roomPort: number,
	workspace: string,
	relayPort: number,
) {
	const peer = startSessionPeer(workspace, [
		"--transport=tcp",
		"--port=" + relayPort,
		"--dial-transports=tcp",
		"--local-control",
	], {
		GLOWCAP_ROOMS_SESSION_RELAY_URL: "ws://127.0.0.1:" + port + "/relay",
	});
	const link = await readAnnounced(peer, { token: "ROOMS-SESSION-LISTENING", who: "reader workspace" });
	await control(workspace, "join", {
		locator: ["127.0.0.1:" + roomPort],
		room: [room],
		nick: ["asker"],
		"exact-nick": ["true"],
	});
	const reader = await browser.newPage();
	reader.on("pageerror", (error) => console.error("[hosted asker page error]", error.message));
	await reader.goto("http://127.0.0.1:" + port);
	await reader.fill("#sessionSetupCapability", link);
	await Promise.all([reader.waitForNavigation(), reader.click("#sessionAttach")]);
	await namedRoomRow(reader, room).click();
	await reader.locator("#line:not([disabled])").waitFor();
	await reader.click("#settingsBtn");
	await reader.click("#sessionTab");
	await reader.locator('#keepHistoryToggle[aria-checked="true"]').click();
	await reader.locator('#keepHistoryToggle[aria-checked="false"]').waitFor();
	await reader.keyboard.press("Escape");
	return reader;
}

async function proveBotExit(
	reader: Page,
	bot: Deno.ChildProcess,
	browser: Browser,
	port: number,
	state: string,
	linkPath: string,
	session: string,
) {
	const roomChip = (page: Page) => page.getByRole("button", { name: /scout.*opens the session/i });
	const roomDialog = (page: Page) => page.getByRole("dialog", { name: /^scout in /i });
	const before = await botRoom(session);
	if (before.seat == null) throw new Error("the bot needs a live seat before its process exits");
	const checkSeat = async () => {
		const current = await botRoom(session);
		if (current.id !== before.id || current.seat !== before.seat) throw new Error("the bot's room seat changed");
	};
	const dialog = roomDialog(reader);
	await dialog.getByRole("combobox").waitFor();
	await markKept(reader);
	bot.kill("SIGKILL");
	if ((await bot.status).signal !== "SIGKILL") throw new Error("the bot did not exit by SIGKILL");
	await dialog.locator(".live-session-status").getByText(liveThreadStatusWords.lost, { exact: true }).waitFor();
	await dialog.getByRole("button", { name: /starting from the room.*opens the full record/i }).waitFor();
	await dialog.getByRole("combobox").waitFor({ state: "hidden" });
	await checkSeat();

	// The native dialog makes the room inert. Its session listing must leave
	// the DOM while the reader can still read the now historical record.
	const sessions = reader.getByRole("group", { name: liveSessionsLabel, includeHidden: true });
	const failures: string[] = [];
	try {
		await sessions.waitFor({ state: "detached", timeout: 5_000 });
	} catch (error) {
		if (!(error instanceof errors.TimeoutError)) throw error;
		failures.push("The room still offers an agent session after its bot exited.");
	}
	await dialog.locator(".live-session-status").getByText(liveThreadStatusWords.lost, { exact: true }).waitFor();
	await reader.keyboard.press("Escape");
	await dialog.waitFor({ state: "hidden" });
	if (!(await reader.locator("#line").evaluate((field) => document.activeElement === field))) {
		failures.push("Closing the historical record did not return focus to the room composer.");
	}

	await startBot(state, linkPath);
	await say(reader, "@scout steps:back after restart");
	await reader.getByText("back after restart", { exact: true }).waitFor();
	await checkSeat();

	// A fresh reader proves the replacement is published and readable before
	// the original reader is asked to follow it through the same page.
	const fresh = await joinAs(browser, port, "fresh", { room });
	fresh.setDefaultTimeout(15_000);
	await roomChip(fresh).press("Enter");
	const record = { name: /back after restart/i };
	await roomDialog(fresh).getByRole("button", record).waitFor();
	await roomDialog(fresh).getByRole("combobox").waitFor();
	try {
		await roomChip(reader).press("Enter");
		await dialog.getByRole("button", record).waitFor();
		const composer = dialog.getByRole("combobox");
		await composer.fill("steps:from the recovered session");
		await composer.press("Enter");
		await dialog.getByRole("button", { name: /from the recovered session.*opens the full record/i }).waitFor();
	} catch (error) {
		if (!(error instanceof errors.TimeoutError)) throw error;
		failures.push("Only the fresh reader could use the replacement agent session: " + error.message);
	}
	if (!(await keptItself(reader))) throw new Error("the original reader reloaded during recovery");
	if (failures.length > 0) throw new Error(failures.join("\n"));
	console.log("A hard bot exit withdraws its session, and the replacement works from the same page and room seat.");
}

async function proveLocalDirectReload(reader: Page) {
	const pending = reader.getByRole("button", { name: /scout.*opens the full record to answer/i });
	const opened = reader.getByRole("dialog").last();
	await reader.click("#settingsBtn");
	await reader.click("#sessionTab");
	const history = reader.locator("#keepHistoryToggle");
	await history.waitFor();
	if (await history.getAttribute("aria-checked") === "true") await history.click();
	await reader.locator('#keepHistoryToggle[aria-checked="false"]').waitFor();
	await reader.keyboard.press("Escape");
	await openDmTo(reader, "scout");

	const ask = async () => {
		await say(reader, "ask-color:");
		await pending.click();
		await opened.getByRole("button", { name: "red", exact: true }).waitFor();
	};
	const reconnect = async () => {
		await reader.reload();
		await namedRoomRow(reader, room).click();
		await openDmTo(reader, "scout");
		await pending.waitFor();
	};
	await ask();
	const recordChunk = /\/LiveOpened-[^/]+\.js$/;
	await reader.route(recordChunk, (route) => route.abort());
	try {
		await reconnect();
		await reader.setInputFiles("#filePick", {
			name: "pending-note.txt",
			mimeType: "text/plain",
			buffer: Buffer.from("A file still in the composer"),
		});
		const file = reader.locator('.composer-file:has-text("pending-note.txt")');
		await file.waitFor();
		await pending.press("Enter");
		const unavailable = reader.getByRole("dialog", { name: liveOpenedFallback });
		await unavailable.getByText(liveOpenedLoadFailed, { exact: true }).waitFor();
		const retry = unavailable.getByRole("button", { name: partTryAgain, exact: true });
		await retry.press("Enter");
		await reader.locator("#settingsUnsavedKeep").press("Enter");
		await retry.and(reader.locator(":focus")).waitFor();
		await reader.keyboard.press("Escape");
		await reader.locator(".live-continued-turns button:focus").waitFor();
		await file.waitFor();
	} finally {
		await reader.unroute(recordChunk);
	}
	let releaseRecord!: () => void;
	const recordReady = new Promise<void>((resolve) => releaseRecord = resolve);
	await reader.route(recordChunk, async (route) => {
		await recordReady;
		await route.continue();
	});
	try {
		await reconnect();
		await pending.press("Enter");
		const loading = reader.getByRole("dialog", { name: liveOpenedFallback });
		await loading.getByText(liveLoading, { exact: true }).waitFor();
		await reader.keyboard.press("Escape");
		await reader.locator(".live-continued-turns button:focus").waitFor();
		await pending.press("Enter");
	} finally {
		releaseRecord();
		await reader.unrouteAll({ behavior: "wait" });
	}
	await opened.getByRole("button", { name: "red", exact: true }).click();
	await reader.keyboard.press("Escape");
	await reader.locator("#log").getByText("accept red", { exact: true }).waitFor();

	// The delivered answer and the withdrawn question arrive on independent feeds.
	await pending.waitFor({ state: "detached" });
	await ask();
	await reconnect();
	await pending.click();
	// Use the page's visibility seam since a headless browser need not mark a
	// background tab hidden. Finish with the recovery refresh suspended.
	await reader.evaluate(() => {
		Object.defineProperty(document, "hidden", { configurable: true, value: true });
		document.dispatchEvent(new Event("visibilitychange"));
	});
	try {
		await opened.getByRole("button", { name: /^Stop:/ }).click();
		await opened.getByText("Stopped", { exact: true }).waitFor();
		await reader.locator(".live-continued-turns").waitFor({ state: "attached" });
	} finally {
		await reader.evaluate(() => {
			Reflect.deleteProperty(document, "hidden");
			document.dispatchEvent(new Event("visibilitychange"));
		});
	}
	// The next recovery read removes the composer listing. The record stays
	// open at its terminal copy and no longer offers Stop or Answer.
	await reader.waitForFunction(() => {
		const row = document.querySelector(".live-continued-turns");
		return row == null || row.parentElement?.hidden === true;
	});
	await opened.getByText("Stopped", { exact: true }).waitFor({ state: "visible" });
	await opened.getByRole("button", { name: /^Stop:/ }).waitFor({ state: "detached" });
	await opened.getByRole("button", { name: "red", exact: true }).waitFor({ state: "detached" });
	await reader.keyboard.press("Escape");
	await reader.locator("#line:focus").waitFor();
	await reader.locator(".live-continued-turns").waitFor({ state: "detached" });
	await say(reader, "steps:after the stopped question");
	await reader.locator("#log").getByText("after the stopped question", { exact: true }).waitFor();
}

async function prove(scenario: "conversations" | "reseat" | "bot-exit" | "local-direct") {
	const idleReseat = scenario === "reseat";
	const state = await Deno.makeTempDir({ prefix: "rooms-agent-session-" });
	const sessionPort = nonEphemeralPort();
	const session = state + "/session";
	const hosted = scenario === "conversations";
	const readerPort = hosted ? nonEphemeralPort() : null;
	const workspace = state + "/reader";
	let browser: Awaited<ReturnType<typeof chromium.launch>> | undefined;
	try {
		await Deno.mkdir(state + "/directory");
		await Deno.mkdir(session);
		const front = spawnWeb({
			args: ["--transport=tcp", idleReseat ? String(nonEphemeralPort()) : "0"],
			cwd: ROOT,
			env: {
				GLOWCAP_RELAY_TCP_PEERS: (readerPort == null ? [sessionPort] : [sessionPort, readerPort])
					.map((peer) => "127.0.0.1:" + peer).join(","),
				GLOWCAP_ROOMS_STATE: state + "/directory",
				GLOWCAP_ROOMS_HISTORY: idleReseat ? "1" : "0",
			},
			stdout: "piped",
			stderr: "inherit",
		});
		const port = await webPort(front);
		const roomPort = await roomPortOf(port);
		const peer = startSessionPeer(session, [
			"--transport=tcp",
			"--port=" + sessionPort,
			"--dial-transports=tcp",
			"--local-control",
		], { GLOWCAP_ROOMS_SESSION_RELAY_URL: "ws://127.0.0.1:" + port + "/relay" });
		await readAnnounced(peer, { token: "ROOMS-SESSION-LISTENING", who: "bot session" });

		browser = await chromium.launch({ args: ["--no-sandbox"] });
		const reader = readerPort == null
			? await joinAs(browser, port, "asker", { room })
			: await joinHostedReader(browser, port, roomPort, workspace, readerPort);
		await control(session, "join", {
			locator: ["127.0.0.1:" + roomPort],
			room: [room],
			nick: ["scout"],
			"exact-nick": ["true"],
		});
		const { link } = await control(session, "access-issue", { label: ["scout"], rights: ["collaborator"] });
		const linkPath = state + "/bot-link";
		await Deno.writeTextFile(linkPath, link, { mode: 0o600 });
		reader.setDefaultTimeout(15_000);
		const bot = await startBot(state, linkPath);

		await reader.locator('#members li:has-text("scout")').waitFor();
		if (scenario === "local-direct") {
			await proveLocalDirectReload(reader);
			return;
		}
		await say(reader, "@scout steps:starting from the room");
		await reader.getByText("starting from the room", { exact: true }).waitFor();
		const chip = reader.getByRole("button", { name: /scout.*opens the session/i });
		await chip.press("Enter");
		const sessionDialog = reader.getByRole("dialog", { name: /^scout in /i });
		const composer = sessionDialog.getByRole("combobox");
		if (scenario === "bot-exit") {
			await proveBotExit(reader, bot, browser, port, state, linkPath, session);
			return;
		}
		if (hosted) {
			const reply = "settings stayed in place";
			await composer.fill("steps-then-wait:" + reply);
			await composer.press("Enter");
			await sessionDialog.locator(".live-session-status").getByText(liveProgressWords.working, { exact: true })
				.waitFor();

			const model = sessionDialog.getByRole("button", { name: /^Model:/ });
			await model.press("Enter");
			const menu = reader.getByRole("menu", { name: "Model", exact: true });
			const selectedModel = menu.getByRole("menuitemradio", { checked: true });
			await selectedModel.and(reader.locator(":focus")).waitFor();
			// A provider refresh withdraws the row under the keyboard.
			// Focus should return to the current choice in the same menu.
			await reader.keyboard.press("ArrowDown");
			const alternative = menu.getByRole("menuitemradio", { checked: false });
			await alternative.and(reader.locator(":focus")).waitFor();
			const trigger = await model.elementHandle();
			const popover = await menu.elementHandle();
			const workRoot = state + "/bot/work";
			const folders: string[] = [];
			for await (const entry of Deno.readDir(workRoot)) if (entry.isDirectory) folders.push(entry.name);
			if (folders.length !== 1) throw new Error("expected one room workspace for the fixture bot");
			const work = workRoot + "/" + folders[0];
			const release = work + "/release";
			const refresh = work + "/current-model-only";
			await Deno.writeTextFile(refresh, "");
			await Deno.writeTextFile(release, "");
			try {
				await sessionDialog.getByText(reply, { exact: true }).waitFor();
				if (!(await model.evaluate((node, previous) => node === previous, trigger))) {
					throw new Error("streaming replaced the model menu trigger");
				}
				if (!(await menu.evaluate((node, previous) => node === previous, popover))) {
					throw new Error("streaming replaced the open model menu");
				}
				await alternative.waitFor({ state: "detached" });
				await selectedModel.and(reader.locator(":focus")).waitFor();
			} finally {
				await Deno.remove(refresh);
				await Deno.remove(release);
				await trigger.dispose();
				await popover.dispose();
			}
			await reader.keyboard.press("Escape");
			await model.and(reader.locator(":focus")).waitFor();
		}
		await composer.fill("ask-color:");
		await composer.press("Enter");
		await sessionDialog.getByRole("button", { name: /ask-color:.*opens the full record/i }).click();
		const answer = reader.getByRole("button", { name: "blue", exact: true });
		const pending = reader.getByRole("button", { name: /scout.*opens the full record to answer/i });
		if (hosted) {
			await answer.waitFor();
			const before = await botRoom(workspace);
			const locatorUrl = "http://127.0.0.1:" + port + "/locator";
			let release!: () => void;
			const held = new Promise<void>((resolve) => release = resolve);
			let gets = 0;
			const holdLocator = async (route: Route) => {
				if (route.request().method() === "GET") {
					gets += 1;
					await held;
				}
				await route.continue();
			};
			await reader.route(locatorUrl, holdLocator);
			try {
				await Promise.all([
					reader.waitForRequest((request) => request.url() === locatorUrl && request.method() === "GET"),
					reader.reload({ waitUntil: "domcontentloaded" }),
				]);
				// Getting the front's locator may help a local workspace choose a
				// route. An attachment uses its saved workspace authority without
				// waiting for that discovery or its five-second fallback.
				await pending.click({ timeout: 4_000 });
				if (gets !== 1) throw new Error("hosted reload must get the front locator exactly once");
			} finally {
				release();
				await reader.unrouteAll({ behavior: "wait" });
			}
			const after = await botRoom(workspace);
			if (before.seat == null || before.seat !== after.seat) {
				throw new Error("reload replaced the reader's room seat");
			}
		}
		await answer.click();
		await reader.getByText("accept blue", { exact: true }).last().waitFor();
		await reader.keyboard.press("Escape");
		if (hosted) await chip.press("Enter");
		await composer.waitFor();
		const answerNotice = sessionDialog.getByText(logActLine("asker", "answer"), { exact: true });
		await answerNotice.waitFor();
		const fitsOneLine = await answerNotice.evaluate((notice) =>
			notice.getBoundingClientRect().height < 2 * parseFloat(getComputedStyle(notice).lineHeight)
		);
		if (!fitsOneLine) throw new Error("the short answer notice wrapped in the session dialog");

		if (idleReseat) {
			await reader.keyboard.press("Escape");
			await sessionDialog.waitFor({ state: "hidden" });
			const before = await botRoom(session);
			if (before.seat == null) throw new Error("the bot's first room membership was absent");
			await restartOnlyRoomServer(front);
			await waitForNewSeat(session, before);

			await chip.press("Enter");
			await composer.waitFor();
			await sessionDialog.getByRole("button", { name: /ask-color:.*opens the full record/i }).waitFor();

			const after = await joinAs(browser, port, "after-reseat", { room });
			after.setDefaultTimeout(20_000);
			await after.getByRole("button", { name: /scout.*opens the session/i }).press("Enter");
			const reopened = after.getByRole("dialog", { name: /^scout in /i });
			await reopened.getByRole("combobox").waitFor();
			const run = await Deno.readTextFile(state + "/bot/bot.log");
			if (
				(run.match(/attached to the session/g) ?? []).length !== 1 ||
				(run.match(/turn [0-9]+ started in conversation/g) ?? []).length !== 2
			) {
				throw new Error("reseat should need neither another hosting attachment nor another agent turn");
			}
			console.log("The idle bot publishes the same agent session after its room membership is replaced.");
		} else {
			await composer.fill("ask-name:");
			await composer.press("Enter");
			await sessionDialog.getByRole("button", { name: /ask-name:.*opens the full record/i }).click();
			await reader.getByRole("dialog").last().getByRole("textbox").waitFor();
			await reader.reload();
			await pending.click();
			await reader.getByRole("dialog").last().getByRole("button", { name: /^Stop:/ }).click();
			await reader.getByRole("dialog").last().getByText("Stopped", { exact: true }).waitFor();

			const cold = await joinAs(browser, port, "late-reader", { room });
			cold.setDefaultTimeout(15_000);
			const coldChip = cold.getByRole("button", { name: /scout.*opens the session/i });
			await coldChip.waitFor();
			if (await cold.getByText("starting from the room", { exact: true }).count() !== 0) {
				throw new Error(
					"the cold reader received the bot's opening message despite room history being disabled",
				);
			}
			const desktop = cold.viewportSize();
			await cold.setViewportSize({ width: 320, height: 740 });
			await coldChip.press("Enter");
			const coldDialog = cold.getByRole("dialog", { name: /^scout in /i });
			await coldDialog.getByRole("combobox").waitFor();
			for (const width of [1100, 320]) {
				await cold.setViewportSize({ width, height: 740 });
				await coldDialog.locator(".modal-head").evaluate((node, hint) => {
					const actions = node.querySelector(".modal-head-actions")!;
					const settings = actions.querySelector(".live-thread-settings")!;
					const close = actions.querySelector("button.modal-head-close")!;
					// Exercise a shared session in the live head, including a
					// hyphenated name that can break when the controls get squeezed.
					const note = document.createElement("p");
					note.className = "live-meta guidance";
					note.textContent = hint;
					const model = settings.querySelector(".live-setting-value")!;
					const current = model.textContent;
					try {
						model.textContent = "review-model";
						actions.insertBefore(note, close);
						const title = node.querySelector("h2")!.getBoundingClientRect();
						const dismiss = close.getBoundingClientRect();
						const controls = settings.getBoundingClientRect();
						const guidance = note.getBoundingClientRect();
						if (title.right > dismiss.left || title.bottom <= dismiss.top || title.top >= dismiss.bottom) {
							throw new Error("The close control moved off the title row");
						}
						if (
							guidance.top < Math.max(dismiss.bottom, controls.bottom) ||
							node.scrollWidth > node.clientWidth
						) {
							throw new Error("Shared settings must have a separate, contained disclosure");
						}
						if (
							model.scrollWidth > model.clientWidth ||
							model.clientHeight > parseFloat(getComputedStyle(model).lineHeight) + 1
						) {
							throw new Error("A short model name was clipped or split");
						}
						if (
							globalThis.innerWidth > 820 &&
							(controls.top >= title.bottom || controls.right > dismiss.left)
						) {
							throw new Error("Desktop settings must fit between the title and close button");
						}
						for (const part of settings.children) {
							if (getComputedStyle(part, "::after").content === '"·"') {
								throw new Error("Extra pill separator");
							}
						}
					} finally {
						model.textContent = current;
						note.remove();
					}
				}, liveSharedSettings);
			}
			await coldDialog.getByRole("button", { name: /^Model:/ }).press("Enter");
			const choices = cold.getByRole("menu", { name: "Model", exact: true });
			await choices.getByRole("menuitemradio", { checked: true }).and(cold.locator(":focus")).waitFor();
			const fits = await choices.evaluate((menu) => {
				const row = menu.querySelector("button")!;
				// Long provider names and many models must still fit a phone.
				for (let i = 0; i < 24; i++) {
					const extra = row.cloneNode(true) as HTMLButtonElement;
					extra.lastElementChild!.textContent = "long-provider-name-".repeat(4);
					menu.append(extra);
				}
				const last = menu.lastElementChild as HTMLButtonElement;
				const reachable = () => {
					last.focus();
					const box = menu.getBoundingClientRect();
					const end = last.getBoundingClientRect();
					return menu.scrollWidth <= menu.clientWidth && box.left >= 0 &&
						box.right <= globalThis.innerWidth &&
						box.top >= 0 && box.bottom <= globalThis.innerHeight && end.bottom <= box.bottom &&
						end.top >= box.top;
				};
				if (!reachable()) return false;
				// Force the other placement with only a few pixels below the trigger.
				const anchor = document.querySelector<HTMLElement>(".live-setting-holder:has([aria-expanded=true])")!;
				const offset = globalThis.innerHeight - anchor.getBoundingClientRect().bottom - 4;
				anchor.style.translate = `0 ${offset}px`;
				try {
					globalThis.dispatchEvent(new Event("resize"));
					row.focus();
					return reachable();
				} finally {
					anchor.style.removeProperty("translate");
					globalThis.dispatchEvent(new Event("resize"));
				}
			});
			if (!fits) throw new Error("the last model cannot be reached on a phone");
			await cold.keyboard.press("Escape");
			const prior = coldDialog.getByRole("button", { name: /turn.*ask-color:/i });
			await prior.press("Enter");
			await cold.getByRole("dialog").last().getByText("accept blue", { exact: true }).waitFor();
			await cold.keyboard.press("Escape");
			await prior.waitFor();
			if (desktop != null) await cold.setViewportSize(desktop);
			const coldComposer = coldDialog.getByRole("combobox");
			await coldComposer.fill("wait-file:must not finish");
			await coldComposer.press("Enter");
			await coldDialog.getByRole("button", { name: /^Stop:/ }).click();
			await coldDialog.getByText("Stopped", { exact: true }).waitFor();

			await cold.keyboard.press("Escape");
			await coldDialog.waitFor({ state: "hidden" });
			await reader.keyboard.press("Escape");
			if (await sessionDialog.isVisible()) await reader.keyboard.press("Escape");
			await sessionDialog.waitFor({ state: "hidden" });
			await openDmTo(reader, "scout");
			await say(reader, "steps:starting from a direct conversation");
			await reader.getByText("starting from a direct conversation", { exact: true }).waitFor();
			await chip.press("Enter");
			const directDialog = reader.getByRole("dialog", { name: "scout", exact: true });
			const directComposer = directDialog.getByRole("combobox");
			await directComposer.waitFor();
			await directDialog.getByRole("button", {
				name: /starting from a direct conversation.*opens the full record/i,
			})
				.waitFor();
			await directDialog.getByText("Asked in your conversation", { exact: true }).waitFor();
			await directComposer.fill("steps:starting from the session");
			await directComposer.press("Enter");
			await directDialog.getByRole("button", {
				name: /starting from the session.*opens the full record/i,
			}).waitFor();
			await directDialog.getByText("Asked in this session", { exact: true }).waitFor();
			await directComposer.fill("ask-color:");
			await directComposer.press("Enter");
			await directDialog.getByRole("button", { name: /ask-color:.*opens the full record/i }).click();
			const directAnswer = reader.getByRole("button", { name: "red", exact: true });
			await directAnswer.waitFor();
			await reader.reload();
			await reader.getByRole("button", { name: /scout.*opens the full record to answer/i }).click();
			await directAnswer.click();
			await reader.getByText("accept red", { exact: true }).last().waitFor();
			await reader.keyboard.press("Escape");
			await chip.press("Enter");
			await directDialog.getByText("Asked in your conversation", { exact: true }).waitFor();
			await directDialog.getByText("Asked in this session", { exact: true }).nth(1).waitFor();
			await reader.keyboard.press("Escape");
			await directDialog.waitFor({ state: "hidden" });
			await confirmTitleLeave(reader);
			await reader.locator('#dmList .dm-open:has-text("scout")').waitFor({ state: "detached" });

			console.log("Agent sessions open in a room and a direct conversation. The room session answers and stops.");
		}
	} finally {
		await browser?.close();
		await reapOwned();
		await Deno.remove(state, { recursive: true });
	}
}

export function proveLocalDirectSession(): Promise<void> {
	return prove("local-direct");
}

if (import.meta.main) {
	await prove("conversations");
	await prove("reseat");
	await prove("bot-exit");
}
