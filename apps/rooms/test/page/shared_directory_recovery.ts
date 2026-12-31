// Adding a directory to an attached workspace, carrying it across a server
// restart, and opening the directory card from Settings.

import type { Page } from "playwright";
import { loopbackTcpDesignator } from "../../lib/peer/locator.ts";
import { stopOwned } from "../support/children.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import { readPort, restartStatefulServer, startStatefulServer } from "../support/rooms_server.ts";
import { fail } from "../support/fail.ts";
import { openDirectoryCardFromSettings, reachDirectoryOnCard } from "./harness.ts";

export async function proveSharedDirectoryRecovery(page: Page, port: number): Promise<void> {
	const state = await Deno.makeTempDir({ prefix: "glowcap-rooms-shared-web-other-room-" });
	let peer: Deno.ChildProcess | null = startStatefulServer(port, state);
	try {
		await readPort(peer);
		await page.click("#newRoomBtn");
		await page.waitForSelector("#newRoomInput", { state: "visible", timeout: 10_000 }).catch(async () => {
			// The field is put away when the page lands in a conversation, so a
			// field that never shows is usually a selection that keeps moving.
			const state = await page.evaluate(() => ({
				path: location.pathname,
				button: document.getElementById("newRoomBtn")?.outerHTML ?? null,
				input: document.getElementById("newRoomInput")?.closest("[hidden], .hidden, details")?.outerHTML?.slice(
					0,
					300,
				) ?? "not in a hidden container",
				rooms: [...document.querySelectorAll("#rooms li, .room-row")].map((row) => row.textContent?.trim())
					.slice(0, 8),
				issues: document.getElementById("issues")?.textContent?.trim() ?? null,
			}));
			fail(`the new-room field did not open on the attached page: ${JSON.stringify(state)}`);
		});
		await page.fill("#newRoomInput", "other-room");
		await page.focus("#newRoomElsewhere");
		await page.press("#newRoomElsewhere", "Enter");
		await page.waitForSelector("#joinForm", { state: "visible" });
		await page.fill("#joinAddressField", loopbackTcpDesignator(port));
		await page.fill("#nick", "setup-member");
		await reachDirectoryOnCard(page);
		await page.fill("#room", "other-room");
		await page.click("#joinBtn");
		await namedRoomRow(page, "other-room", false, "membership-joined").waitFor({ timeout: 30_000 })
			.catch(async () => {
				console.error("FOREIGN-DIRECTORY-VIEW", await page.locator("body").innerText());
				const review = page.getByRole("button", { name: "Review", exact: true });
				if (await review.count() > 0) {
					await review.first().click();
					console.error("FOREIGN-DIRECTORY-REVIEW", await page.locator("body").innerText());
				}
				fail("an attached session could not add and join another directory");
			});

		await stopOwned(peer);
		peer = null;
		await namedRoomRow(page, "other-room", false, "membership-joining").waitFor({ timeout: 30_000 })
			.catch(() => fail("an attached session did not expose a room whose directory restarted"));
		peer = await restartStatefulServer(port, state);
		await namedRoomRow(page, "other-room", false, "membership-joined").waitFor({ timeout: 60_000 })
			.catch(async () => {
				console.error("FOREIGN-DIRECTORY-REJOIN", await page.locator("body").innerText());
				fail("an attached session did not rejoin its room after the directory restarted");
			});

		await page.click("#newRoomBtn");
		await page.fill("#newRoomInput", "after-restart");
		await page.press("#newRoomInput", "Enter");
		await namedRoomRow(page, "after-restart", false, "membership-joined").waitFor({ timeout: 30_000 })
			.catch(() => fail("an attached session could not join another room after its directory restarted"));

		await page.click("#settingsBtn");
		await page.click("#connectionTab");
		await openDirectoryCardFromSettings(page);
		const centered = await page.evaluate(() => {
			const dialog = document.querySelector<HTMLDialogElement>("#dircardTitle")?.closest("dialog");
			const card = document.querySelector<HTMLElement>("#dircardTitle")?.closest(".modal-card");
			if (dialog == null || card == null) return null;
			const bounds = card.getBoundingClientRect();
			return {
				modal: dialog.matches(":modal"),
				left: bounds.left,
				right: innerWidth - bounds.right,
				delta: Math.abs(bounds.left + bounds.width / 2 - innerWidth / 2),
			};
		});
		if (centered == null || !centered.modal || centered.delta > 1) {
			fail(`the attached directory card was not a centered top-layer modal: ${JSON.stringify(centered)}`);
		}
		await page.click("#dircardClose");
	} finally {
		if (peer !== null) await stopOwned(peer).catch(() => {});
		await Deno.remove(state, { recursive: true }).catch(() => {});
	}
}
