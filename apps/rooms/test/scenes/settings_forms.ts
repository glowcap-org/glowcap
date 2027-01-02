/// <reference lib="dom" />
// Settings whose submit changes browser startup state get an isolated profile:
// the proof presses the real controls and crosses the reload they promise,
// without changing the profile used by the rest of the whole-page scenario.

import type { Browser } from "playwright";
import { fail } from "../support/fail.ts";
import { activeComposer } from "./harness.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { BUSY_DELAY_MS } from "../../web/ui/behavior/presentation.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import { keepWorkspace, proveSeparateWorkspaceOpensSetup } from "./shared_session_moves.ts";

export async function run(browser: Browser, httpPort: number): Promise<void> {
	const context = await browser.newContext();
	const page = await context.newPage();
	page.on("console", (message) => {
		if (message.type() === "error" || message.type() === "warning") {
			console.error(`SETTINGS-PAGE ${message.type()}: ${message.text()}`);
		}
	});
	page.on("pageerror", (error) => console.error(`SETTINGS-PAGE error: ${error.message}`));
	try {
		// Stand an obsolete prerelease schema on the page's origin before Rooms
		// runs. Only the explicit browser-data action may delete it; opening the
		// current archive never translates or silently erases unknown rows.
		await page.goto(`http://127.0.0.1:${httpPort}/page.css`);
		await page.evaluate(() =>
			new Promise<void>((resolve, reject) => {
				const drop = indexedDB.deleteDatabase("rooms-history");
				drop.onerror = () => reject(drop.error);
				drop.onsuccess = () => {
					const open = indexedDB.open("rooms-history", 2);
					open.onupgradeneeded = () => {
						const db = open.result;
						const lines = db.createObjectStore("lines", { autoIncrement: true });
						lines.createIndex("pair", "pair");
						const records = db.createObjectStore("archive-records", { keyPath: "key" });
						records.createIndex("revision", "revision", { unique: true });
						db.createObjectStore("archive-meta", { keyPath: "key" });
					};
					open.onerror = () => reject(open.error);
					open.onsuccess = () => {
						const db = open.result;
						const tx = db.transaction("lines", "readwrite");
						tx.objectStore("lines").add({
							pair: "old-directory\u0000alice",
							from: "alice",
							text: "prerelease plaintext",
							mine: false,
							at: 1,
						});
						tx.onerror = () => reject(tx.error);
						tx.oncomplete = () => {
							db.close();
							resolve();
						};
					};
				};
			})
		);
		// Returning users must reach explicit deletion even when preflight
		// refuses their storage. This choice has no workspace authority.
		await page.evaluate(() => {
			const tab = crypto.randomUUID();
			sessionStorage.setItem("rooms.managed-tab", tab);
			localStorage.setItem(`rooms.workspace-choice.${tab}`, "yes");
		});
		await page.goto(`http://127.0.0.1:${httpPort}/`);
		await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
		await page.waitForSelector("#sessionSetup");
		await page.locator(".session-setup-advanced summary").click();
		await page.getByRole("button", { name: "Delete browser data…" }).click();
		await Promise.all([
			page.waitForNavigation({ waitUntil: "domcontentloaded" }),
			page.getByRole("button", { name: "Delete browser data", exact: true }).click(),
		]);
		await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
		await page.waitForSelector("#sessionSetup");
		await establishLocalSession(page);
		await page.fill("#room", "refresh-state");
		await page.fill("#nick", "refresh-member");
		await page.click("#joinBtn");
		await namedRoomRow(page, "refresh-state").waitFor().catch(async () => {
			const state = await page.evaluate(() => ({
				button: document.getElementById("joinBtn")?.textContent,
				disabled: (document.getElementById("joinBtn") as HTMLButtonElement | null)?.disabled,
				room: (document.getElementById("room") as HTMLInputElement | null)?.value,
				nick: (document.getElementById("nick") as HTMLInputElement | null)?.value,
				error: document.querySelector("#joinForm .said[data-kind=failure]:not(:empty)")?.textContent,
				setup: document.getElementById("sessionSetup") !== null,
				rooms: [...document.querySelectorAll("#roomList .rname")].map((row) => ({
					text: row.textContent,
					visible: row.getClientRects().length > 0,
				})),
				path: location.pathname,
				joinCard: document.querySelector(".join-card")?.getAttribute("class"),
				rail: getComputedStyle(document.getElementById("roomList")!).display,
			}));
			fail(`The isolated settings profile did not join refresh-state: ${JSON.stringify(state)}`);
		});
		await page.click("#settingsBtn");
		await page.click("#sessionTab");
		const historyCopy = await page.locator("#historyWhere").elementHandle();
		await page.locator("#historyWhere").evaluate((node) => {
			const animate = node.animate;
			node.animate = function (...args) {
				const animation = animate.apply(this, args);
				const keys = animation.effect instanceof KeyframeEffect ? animation.effect.getKeyframes() : [];
				node.setAttribute("data-proof-copy-motion", JSON.stringify(keys));
				return animation;
			};
			const panel = node.closest("#sessionPanel");
			new MutationObserver(() => {
				if (document.getElementById("sessionChangesOpen") == null || node.hasAttribute("data-proof-listed")) {
					return;
				}
				node.setAttribute("data-proof-listed", String(performance.now()));
			}).observe(panel ?? document, { childList: true, subtree: true });
		});
		if (!await page.isChecked("#keepHistoryToggle")) {
			fail("Message history did not start with its remembered choice");
		}
		const box = await page.evaluate(async () => {
			const toggle = () => document.getElementById("keepHistoryToggle");
			const well = toggle()!.closest(".well") as HTMLElement;
			const press = async (asked: boolean) => {
				(asked ? toggle() : document.getElementById("historyKeep"))!.click();
				// The switch leaves while its question stands in for it.
				do await new Promise(requestAnimationFrame); while (toggle() == null !== asked);
			};
			const goals: string[] = [];
			const animate = well.animate;
			well.animate = (frames, timing) => {
				goals.push(...(frames as { height?: string[] }).height ?? []);
				return animate.call(well, frames, timing);
			};
			await press(true);
			const grows = goals.length > 0;
			// The answer grows out from its label when its progress mark comes.
			const answer = document.getElementById("historyErase")!;
			const label = document.createRange();
			label.selectNodeContents(answer);
			const stood = { left: label.getBoundingClientRect().left, width: answer.offsetWidth };
			answer.setAttribute("data-busy", "");
			await Promise.resolve();
			const ring = {
				moves: answer.offsetWidth - stood.width,
				slips: Math.round(label.getBoundingClientRect().left - stood.left),
				grows: answer.getAnimations().length > 0,
			};
			answer.removeAttribute("data-busy");
			// The question leaves while the box is on its way to holding it.
			for (const motion of well.getAnimations()) motion.currentTime = 60;
			await press(false);
			// A change that lands on the way starts another move from where this one is.
			while (well.getAnimations().length > 0) {
				await Promise.allSettled(well.getAnimations().map((motion) => motion.finished));
			}
			const settles = goals.at(-1) === `${well.offsetHeight}px`;
			const kept = toggle()!.getAttribute("aria-checked") === "true";
			await press(true);
			return { grows, ring, settles, kept, goals, height: well.offsetHeight };
		});
		if (!box.grows) fail("The box around Message history jumped to the height of its question");
		if (!box.ring.grows || box.ring.moves !== 0 || box.ring.slips !== 0) {
			fail(`An answer jumped when its progress mark came: ${JSON.stringify(box.ring)}`);
		}
		if (!box.settles) {
			fail(
				`The box around Message history jumped at the end of a move it changed on its way: ${
					JSON.stringify(box)
				}`,
			);
		}
		if (!box.kept) fail("Message history turned off when its question was answered with keeping it");
		await page.locator("#historyErase").evaluate((answer) => {
			answer.addEventListener("click", () => {
				document.getElementById("historyWhere")!.setAttribute("data-proof-pressed", String(performance.now()));
			}, { capture: true, once: true });
		});
		await page.click("#historyErase");
		await page.waitForFunction(() =>
			document.getElementById("keepHistoryToggle")?.getAttribute("aria-checked") === "false"
		);
		if (await page.isChecked("#keepHistoryToggle")) {
			fail("Message history did not turn off when its switch was pressed");
		}
		const copy = await page.locator("#historyWhere").evaluate((node, before) => ({
			stable: node === before,
			style: getComputedStyle(node).fontStyle,
			keyframes: node.getAttribute("data-proof-copy-motion") ?? "",
			waited: Number(node.getAttribute("data-proof-listed") ?? Infinity) -
				Number(node.getAttribute("data-proof-pressed")),
		}), historyCopy);
		// A save that outlasts the busy wait may be listed while it runs.
		if (copy.waited < BUSY_DELAY_MS) fail("a choice still being saved was listed as an unfinished change");
		if (
			!copy.stable || copy.style !== "italic" || !copy.keyframes.includes("opacity") ||
			copy.keyframes.includes("translate") || copy.keyframes.includes("transform")
		) {
			fail(`Changing status did not fade in its existing line: ${JSON.stringify(copy)}`);
		}
		await historyCopy?.dispose();
		await page.reload();
		await page.waitForSelector("[data-sendable] #line").catch(async () => {
			fail(
				`The history-disabled workspace did not become interactive after reload: ${
					JSON.stringify(await page.evaluate(() => document.body.innerText))
				}`,
			);
		});
		await page.click("#settingsBtn");
		await page.click("#sessionTab");
		if (await page.isChecked("#keepHistoryToggle")) {
			fail("Message history did not retain its disabled choice across reload");
		}
		const stores = await page.evaluate(() =>
			new Promise<string[]>((resolve, reject) => {
				const open = indexedDB.open("rooms-history");
				open.onerror = () => reject(open.error);
				open.onsuccess = () => {
					const db = open.result;
					resolve(Array.from(db.objectStoreNames).sort());
					db.close();
				};
			})
		);
		if (JSON.stringify(stores) !== JSON.stringify(["archive-blobs", "archive-meta", "archive-records"])) {
			fail(`Message history did not recreate the current schema: ${JSON.stringify(stores)}`);
		}
		await page.click("#keepHistoryToggle");
		await page.waitForFunction(() =>
			document.getElementById("keepHistoryToggle")?.getAttribute("aria-checked") === "true"
		);
		if (!await page.isChecked("#keepHistoryToggle")) {
			fail("Message history did not turn on when its switch was pressed again");
		}
		await page.reload();
		await page.waitForSelector("[data-sendable] #line");
		await page.click("#settingsBtn");
		await page.click("#sessionTab");
		if (!await page.isChecked("#keepHistoryToggle")) {
			fail("Message history did not retain its enabled choice across reload");
		}
		await page.click("#holdingsTab");
		await page.click("#opsListenersToggle");
		// This is an uncommitted form value, never acquired authority. Exercise
		// the current complete-URI grammar while the discard checks retain it.
		await page.fill(
			"#capabilityValueUri",
			"ocapn://127.0.0.1%3A1234.tcp/s/ZGlzY2FyZC10aGlzLWNhcGFiaWxpdHktZHJhZnQ",
		);
		await page.getByRole("button", { name: "Save", exact: true }).click();
		await page.waitForSelector("#capabilityValueTitle", { state: "detached" });
		if (await page.getAttribute("#opsListenersToggle", "aria-checked") !== "true") {
			fail("the capability draft did not survive its value editor");
		}
		await page.click("#sessionTab");
		await page.click("#holdingsTab");
		if (await page.getAttribute("#opsListenersToggle", "aria-checked") !== "true") {
			fail("a tab switch discarded the capability draft");
		}
		await page.click("#settingsClose");
		await page.waitForSelector("#settingsUnsavedTitle");
		await page.click("#settingsUnsavedDiscard");
		await page.waitForSelector("#settingsTitle", { state: "detached" });
		await page.click("#settingsBtn");
		await page.click("#holdingsTab");
		if (await page.getAttribute("#opsListenersToggle", "aria-checked") !== "false") {
			fail("discarding Settings left the capability draft in its long-lived provider");
		}
		await page.click("#connectionTab");
		const homeHint = await page.locator("#homeDirectoryHint").evaluate((node) => ({
			style: getComputedStyle(node).fontStyle,
			animations: node.getAnimations().length,
		}));
		if (homeHint.style !== "italic" || homeHint.animations !== 0) {
			fail(`Static field guidance animated separately from its tab: ${JSON.stringify(homeHint)}`);
		}
		await page.click('input[name="dm"][value="relay"]');
		await page.click("#sessionTab");
		await keepWorkspace(page);
		await page.click("#connectionTab");
		if (!await page.isChecked('input[name="dm"][value="relay"]')) {
			fail("a tab switch discarded the direct-message draft");
		}
		await page.click("#settingsClose");
		await page.waitForSelector("#settingsUnsavedTitle");
		const unsaved = await page.evaluate(() => ({
			message: document.getElementById("settingsUnsavedMessage")?.textContent?.trim() ?? "",
			openDialogs: document.querySelectorAll("dialog.modal[open]").length,
			settingsOpen: document.getElementById("settingsTitle") !== null,
		}));
		if (
			unsaved.openDialogs !== 2 || !unsaved.settingsOpen || unsaved.message.includes("undefined") ||
			!unsaved.message.includes("Your unsaved changes will be lost")
		) fail(`the unsaved-settings guard was not a complete stacked modal: ${JSON.stringify(unsaved)}`);
		await page.keyboard.press("Escape");
		await page.waitForSelector("#settingsUnsavedTitle", { state: "detached" });
		await page.waitForSelector("#settingsTitle", { state: "visible" });
		await page.click("#holdingsTab");
		await page.click("#opsListenersToggle");
		await page.fill("#capabilityValueUri", "ocapn://127.0.0.1%3A1234.tcp/s/ZGlzY2FyZC1iZWZvcmUtcmVsb2Fk");
		await page.getByRole("button", { name: "Save", exact: true }).click();
		await page.waitForSelector("#capabilityValueTitle", { state: "detached" });
		await page.click("#connectionTab");
		const room = new URL(page.url());
		await page.click("#dmSave");
		await page.waitForSelector("#settingsUnsavedTitle");
		// Saving rewrites the URL before the old session closes. Only the next
		// document can demonstrate restoration of the saved membership.
		await Promise.all([
			page.waitForEvent("domcontentloaded"),
			page.click("#settingsUnsavedDiscard"),
		]);
		await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
		const restored = new URL(page.url());
		if (restored.pathname !== room.pathname || restored.hash !== room.hash) {
			fail("Saving the connection changed the open room address");
		}
		await activeComposer(page).waitFor({ timeout: 20_000 })
			.catch(() => fail("The saved room did not become interactive after reload"));
		await page.waitForFunction(() =>
			[...document.querySelectorAll("#members li")].some((row) => row.textContent?.includes("refresh-member"))
		).catch(() => fail("refresh rejoined under no name or a changed nickname"));
		await page.click("#settingsBtn");
		await page.click("#connectionTab");
		if (!await page.isChecked('input[name="dm"][value="relay"]')) {
			fail("Save and reload did not preserve the selected direct-message connection");
		}
		await page.click("#holdingsTab");
		if (await page.getAttribute("#opsListenersToggle", "aria-checked") !== "false") {
			fail("Save and reload carried another form's discarded draft across the reload");
		}
		await page.click("#sessionTab");
		await page.getByText("Local session", { exact: true }).waitFor();
		if (await page.locator("#currentSessionCapability").count() !== 0) {
			fail("a browser-owned local session invented an attachable capability");
		}
		await page.getByRole("button", { name: "Export or reset…" }).click();
		await page.waitForSelector("#sessionDataTitle");
		if ((await page.textContent("#sessionDataTitle"))?.trim() !== "Local session data") {
			fail("the state modal did not identify its local authority owner");
		}
		// Including saved links is a choice for this visit only.
		await page.locator("#stateIncludeCapabilities").check();
		await page.locator(".session-data-modal").getByRole("button", { name: "Close", exact: true }).click();
		await page.waitForSelector("#sessionDataTitle", { state: "hidden" });
		await page.click("#sessionDataOpen");
		if (await page.locator("#stateIncludeCapabilities").isChecked()) {
			fail("a new export inherited the previous visit's saved-link choice");
		}
		const download = page.waitForEvent("download");
		await page.click("#stateDownload");
		const saved = await download;
		if (saved.suggestedFilename() !== "glowcap-rooms-state.json") {
			fail(`Rooms state downloaded as ${saved.suggestedFilename()}`);
		}
		const downloadPath = await saved.path();
		if (downloadPath == null) fail("the Rooms state download had no readable file");
		const document = JSON.parse(await Deno.readTextFile(downloadPath));
		if (
			document.version !== 1 || document.kind !== "rooms-presentation" || document.view == null ||
			!document.conversations.some((row: { label: string }) => row.label === "refresh-state")
		) {
			fail(`the presentation export lost its view or conversation: ${JSON.stringify(document)}`);
		}
		document.view.theme = document.view.theme === "dark" ? "light" : "dark";
		const importedTheme = document.view.theme;
		const importPath = await Deno.makeTempFile({ suffix: ".json" });
		try {
			await Deno.writeTextFile(importPath, JSON.stringify(document));
			await page.setInputFiles("#stateImport", importPath);
			await page.waitForFunction(() => document.querySelector(".file-pick[data-chosen]") !== null).catch(() =>
				fail("the file picker did not show the chosen file")
			);
			await page.click("#stateImportGo");
			await page.waitForFunction((theme) => document.documentElement.dataset.theme === theme, importedTheme);
			await page.waitForSelector(".session-data-modal .file-pick[data-chosen]", { state: "detached" })
				.catch(() => fail("a committed state import kept its selected file as an unsaved draft"));
			const restoredTheme = await page.evaluate(() => document.documentElement.dataset.theme);
			if (restoredTheme !== importedTheme) fail("importing state did not restore browser preferences");
			await page.locator(".session-data-modal").getByRole("button", { name: "Close", exact: true }).click();
			await page.click("#settingsClose");
			await page.reload();
			await page.waitForSelector("[data-sendable] #line");
			if (await page.evaluate(() => document.documentElement.dataset.theme) !== importedTheme) {
				fail("imported preferences did not survive reload");
			}
			await proveSeparateWorkspaceOpensSetup(page);
		} finally {
			await Deno.remove(importPath).catch(() => {});
		}
	} finally {
		await context.close();
	}
}
