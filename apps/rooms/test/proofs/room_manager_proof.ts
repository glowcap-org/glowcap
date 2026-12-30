import { spawnWeb, webPort } from "../support/web_front.ts";
// A saved room manager capability, across the reload that re-enters the room.
//
// Two facts in this page look like one. The card draws the manager capability
// from the workspace's own saved sturdyref, which survives anything, and the
// acts beside it need the live capability the room took when it was entered,
// which does not. Nothing on screen tells them apart: the locator is drawn, the
// button is enabled, and the refusal only arrives once it is pressed.
//
// The join that mints a manager and the re-entry that has to recover it are
// different arms of the same function. Entering a name the directory already
// knows answers with a room and no authority, because minting one there would
// hand management to whoever walked in. That arm is the one every reload of a
// managed room takes, so it is the one that can quietly drop what the page
// already held, and the page would go on drawing the capability it could no
// longer use.
//
// So this reloads a page that manages two rooms and presses the act. Reading
// the card proves nothing: a manager that is drawn and a manager that works are
// separate claims, and only the second is worth having.
//
// Validated by breaking the code it watches. Discarding the caller's saved
// authority in `enterRoom`, taking the ordinary entry's empty answer as the
// whole truth, leaves the locator on screen and fails here on the press, which
// is the defect this exists for. The check before the reload is the calibration:
// it fails the same way if the join never minted a manager at all, so a failure
// after the reload cannot be a proof that was aimed wrong.
//
// Needs deno, the wasm module (`zig build wasm-host`), the installed archives,
// and a Playwright Chromium.
// Run: `zig build rooms-web-manager`.

/// <reference lib="dom" />

import { chromium } from "playwright";
import { establishLocalSession } from "../support/session_setup.ts";
import { reapOwned } from "../support/children.ts";
import { openRailRoom } from "../support/private_room_page.ts";
import { fail } from "../support/fail.ts";
import { ROOT } from "../support/paths.ts";
import { accessModerated, accessPrivate } from "../../lib/text/conversation_card.ts";
import { roomLinkRevoke, roomRevokeAuthority } from "../../lib/text/room_authority.ts";
import { waitForHttp } from "../support/rooms_server.ts";

const front = spawnWeb({
	args: ["--transport=tcp", "0"],
	cwd: ROOT,
	stdout: "piped",
	stderr: "inherit",
});
const httpPort = await webPort(front);

const deadline = setTimeout(() => fail("room-manager scenario timed out after 240s"), 240_000);

let browser: Awaited<ReturnType<typeof chromium.launch>> | null = null;
try {
	await waitForHttp(httpPort);
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const tab = await browser.newPage();
	tab.on("pageerror", (error) => console.error("  [page error]", error.message));

	await tab.goto(`http://127.0.0.1:${httpPort}/`);
	await establishLocalSession(tab);
	await tab.fill("#nick", "ada");
	await tab.fill("#room", "workshop");
	await tab.click("#joinBtn");
	await tab.waitForSelector("#line:not([disabled])", { timeout: 60_000 });

	/** Open this conversation's card on its Capabilities panel, and wait for the
	 * panel itself rather than for one element inside it: the card keeps both
	 * panels mounted, so a manager locator is findable while About is the one on
	 * screen, and pressing then reads whatever the other panel last said. */
	const openCapabilities = async (room: string) => {
		await tab.click("#roomAbout");
		await tab.locator("dialog.modal", { hasText: `#${room}` }).waitFor({ timeout: 30_000 });
		await tab.click("#convcardCapabilitiesTab");
		await tab.waitForSelector("#convcardCapabilitiesPanel", { state: "visible", timeout: 30_000 })
			.catch(() => fail(`the ${room} card never showed its capabilities`));
		await tab.waitForSelector("#convcardManager", { state: "visible", timeout: 30_000 })
			.catch(() => fail(`${room} drew no manager capability, so there was nothing to press`));
	};

	const cardText = async () =>
		((await tab.innerText("dialog.modal").catch(() => "")) ?? "").replace(/\s+/g, " ").slice(0, 320);

	/** Press the act the manager capability is the authority for, and hold the
	 * page to the room answering it. The card shows the new access only once the
	 * room has spoken, and a refusal leaves the old one. */
	const changeAccess = async (when: string, standing: string) => {
		await tab.locator("#convcardRoomPolicy").click();
		await tab.locator("#convcardRoomAccessStanding", { hasText: standing }).waitFor({ timeout: 30_000 })
			.catch(async () =>
				fail(`${when}: the room drew a manager capability it could not use: ${await cardText()}`)
			);
	};

	/** Revoke the room link, which the page says in a notice over the card, then
	 * close the card under that notice. */
	const revokeLink = async (when: string) => {
		// A toast already on screen goes on its own; dismissing races that, so ask
		// for an empty tray and let whichever happens first satisfy it.
		for (let tries = 0; tries < 12; tries += 1) {
			if (await tab.locator("#toasts .toast").count() === 0) break;
			await tab.locator("#toasts .toast-dismiss").first().click({ timeout: 2_000 }).catch(() => {});
		}
		await tab.click("#convcardRoomLinkRevokeAsk");
		await tab.getByRole("group", { name: roomLinkRevoke }).getByRole("button", { name: roomRevokeAuthority })
			.click();
		await tab.waitForSelector('dialog.modal[open] #toasts .toast[data-kind="success"]', { timeout: 30_000 })
			.catch(async () => fail(`${when}: the revoked room link was not said: ${await cardText()}`));
		// The notice stays the same element as the card closes under it, so it
		// keeps its time, and its entrance runs on from where it was instead of
		// playing again. The verdict is read in the first frame the stack is out
		// of the card, while an entrance played again would still run. The mark
		// waits for the notice to have entered, so no motion starts after it.
		await tab.waitForSelector(
			'dialog.modal[open] #toasts .toast-slot:not(.is-entering) .toast[data-kind="success"]',
		);
		await tab.evaluate(() => {
			const slot = document.querySelector('dialog.modal[open] #toasts .toast[data-kind="success"]')?.closest(
				".toast-slot",
			);
			if (slot == null) return;
			Reflect.set(slot, "proofMark", true);
			Reflect.set(slot, "proofAnimations", slot.getAnimations({ subtree: true }));
		});
		await tab.click("#convcardClose");
		const verdict = await tab.waitForFunction(
			() => {
				const stack = document.getElementById("toasts");
				if (stack == null || stack.closest("dialog") != null) return false;
				const slot = stack.querySelector('.toast[data-kind="success"]')?.closest(".toast-slot");
				if (slot == null || Reflect.get(slot, "proofMark") !== true) return "drawn again";
				const before: unknown = Reflect.get(slot, "proofAnimations");
				const running = slot.getAnimations({ subtree: true });
				const again = running.filter((animation) => !Array.isArray(before) || !before.includes(animation));
				return again.length === 0
					? "kept"
					: again.map((animation) =>
						animation instanceof CSSAnimation
							? animation.animationName
							: animation instanceof CSSTransition
							? animation.transitionProperty
							: "an animation"
					).join(", ");
			},
			undefined,
			{ timeout: 10_000 },
		).then((answer) => answer.jsonValue())
			.catch(() => fail(`${when}: the notices stayed in the closed card`));
		if (verdict === "drawn again") {
			fail(`${when}: the notice was drawn again as the card closed, so it started over`);
		}
		if (verdict !== "kept") fail(`${when}: the notice moved again as the card closed: ${verdict}`);
	};

	// Calibration. This page just minted this manager, so the act must carry. A
	// failure here is a proof aimed wrong, not the defect below.
	await openCapabilities("workshop");
	await changeAccess("before any reload", accessModerated);
	await tab.click("#convcardClose");

	// A second managed room, so the reload below is a workspace rejoining its
	// rooms rather than one room's lucky path. Nothing is pressed in it: one
	// room already carries the claim, and every extra press is another way for
	// this proof to fail for a reason that is not the one it is about.
	await tab.click("#newRoomBtn");
	await tab.fill("#newRoomInput", "atelier");
	await tab.press("#newRoomInput", "Enter");
	await tab.waitForSelector("#line:not([disabled])", { timeout: 60_000 });
	// The composer was already enabled by the room above, so waiting for it
	// proves nothing about this one. The rail row is what says the second room
	// exists, and the reload below is only a workspace rejoining its rooms if
	// there are two of them.
	await tab.waitForFunction(
		() =>
			[...document.querySelectorAll("#roomList li")].some((li) =>
				(li.querySelector(".rname")?.textContent ?? "") === "atelier"
			),
		undefined,
		{ timeout: 60_000 },
	).catch(() => fail("the second managed room never reached the rail, so the reload had one room to rejoin"));
	// ── The page is reloaded, and re-enters both rooms by name ───────────
	// The room pressed here is the one entered first, so what is recovered is a
	// capability this workspace saved a reload ago rather than one just minted.
	await tab.reload();
	await tab.waitForSelector("#line:not([disabled])", { timeout: 60_000 })
		.catch(() => fail("the reloaded page never re-entered a room"));

	// Marked, because the calibration press above is what a manager capability
	// does: it moved this room's access one on, from open to moderated, and a
	// moderated room draws its observer where an open one draws a hash. The join
	// card reads that same live answer when this known room is named: its default
	// open intent cannot relabel an existing moderated room beside a fixed lock.
	await tab.click(".wordmark-link");
	await tab.waitForSelector("#joinForm", { state: "visible", timeout: 30_000 });
	await tab.fill("#room", "workshop");
	await tab.waitForSelector("#joinPrivate[aria-disabled=true]", { timeout: 30_000 })
		.catch(() => fail("the join card did not recognize the managed room's live access"));
	const knownRoomLabel = (await tab.textContent('label[for="room"]'))?.trim();
	if (knownRoomLabel !== "Moderated room") {
		fail(`the join card called a known moderated room ${JSON.stringify(knownRoomLabel)}`);
	}
	await openRailRoom(tab, "workshop", true);
	await tab.waitForSelector("#line:not([disabled])", { timeout: 60_000 });
	await openCapabilities("workshop");
	await changeAccess("after the reload", accessPrivate);
	await revokeLink("after the reload");

	console.log(
		"PASS: a reloaded workspace re-entered the rooms it manages by name and kept its saved " +
			"manager capability usable, not merely drawn",
	);
} finally {
	clearTimeout(deadline);
	if (browser) await browser.close().catch(() => {});
	await reapOwned();
}
Deno.exit(0);
