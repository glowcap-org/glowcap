// The browser's complete Peering lifecycle. A room on a second directory is
// offered through the visible picker. Publishing lands a live row. Dropping
// the capability releases its lease without inventing a revoke.
// The listing therefore occupies the namespace until this publisher Session
// disconnects. Reload proves that backstop by publishing the exact name again,
// then the row's own Revoke proves ordinary exact retirement.

import type { Page } from "playwright";
import { removeCapability, savedCapabilityNames, takeCapability } from "./capability_set.ts";
import { alreadyInRoom } from "../../lib/text/attached.ts";
import { fail } from "../support/fail.ts";
import { confirmRoomDeletion, reachDirectoryOnCard } from "./harness.ts";
import { namedRoomRow } from "../support/conversation_row.ts";

async function joinForeignRoom(tab: Page, foreignLocator: string): Promise<void> {
	await tab.setViewportSize({ width: 1280, height: 800 });
	await tab.click("#newRoomBtn");
	await tab.fill("#newRoomInput", "annex");
	await tab.focus("#newRoomElsewhere");
	await tab.press("#newRoomElsewhere", "Enter");
	await tab.waitForSelector("#joinForm", { timeout: 10_000 })
		.catch(() => fail("the rail offered no way to reach a room on another server"));
	await tab.fill("#joinAddressField", foreignLocator);
	if (await reachDirectoryOnCard(tab, "annex") === "question") await tab.click("#joinBtn");
	await tab.waitForSelector("[data-sendable] #line", { timeout: 30_000 })
		.catch(() => fail("the second directory's room did not open for the peering scene"));
}

async function takePeering(tab: Page, peeringSwiss: string): Promise<void> {
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#holdingsTab");
	await tab.waitForSelector("#holdingsPanel", { state: "attached" });
	await takeCapability(tab, "#opsPeeringToggle", peeringSwiss);
	await tab.waitForSelector("#opsBtn", { timeout: 15_000 })
		.catch(() => fail("taking the peering capability did not land its toggle on"));
}

async function openPeeringPane(tab: Page): Promise<void> {
	await tab.click("#opsBtn");
	await tab.waitForSelector("#operationsTitle");
	await tab.waitForSelector("#peeringSource");
}

async function publish(tab: Page, source: string): Promise<void> {
	await tab.selectOption("#peeringSource", source);
	await tab.fill("#peeringName", "annex-here");
	await tab.click("#peeringPublish");
}

async function dropCapability(tab: Page): Promise<void> {
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#holdingsTab");
	await tab.waitForSelector("#holdingsPanel", { state: "attached" });
	await removeCapability(tab, "#opsPeeringToggle");
	await tab.click("#settingsClose");
	await tab.waitForSelector("#settingsTitle", { state: "hidden" });
}

async function leaveRoom(tab: Page, name: string): Promise<void> {
	const room = namedRoomRow(tab, name);
	await room.locator(".room-open").click();
	await tab.waitForSelector("#opsPage", { state: "detached" });
	await room.hover();
	await room.locator(".room-leave").click();
	await confirmRoomDeletion(tab, name);
	await room.waitFor({ state: "detached", timeout: 15_000 })
		.catch(() => fail(`the peering scene could not leave ${name}`));
}

async function openListing(tab: Page): Promise<void> {
	await tab.click("#newRoomBtn");
	await tab.fill("#newRoomInput", "annex-here");
	await tab.press("#newRoomInput", "Enter");
}

async function sayIn(tab: Page, name: string, text: string): Promise<void> {
	await namedRoomRow(tab, name, true).waitFor({ timeout: 15_000 })
		.catch(() => fail(`${name} did not open`));
	await tab.waitForSelector("[data-sendable] #line", { timeout: 30_000 })
		.catch(() => fail(`${name} opened without a seat`));
	await tab.fill("#line", text);
	await tab.press("#line", "Enter");
	await tab.locator("#log").getByText(text, { exact: true }).waitFor({ timeout: 15_000 })
		.catch(() => fail(`a line said in ${name} did not land`));
}

/** The session that published the room is in it, so entering the listing by
 * its name here opens the conversation that session has. */
async function openHeldRoom(tab: Page): Promise<void> {
	await openListing(tab);
	await tab.locator("#log").getByText(alreadyInRoom, { exact: true }).waitFor({ timeout: 15_000 })
		.catch(() => fail("the listing of a room already open did not say so"));
	await sayIn(tab, "annex", "still in the room");
	if (await namedRoomRow(tab, "annex-here").count() !== 0) fail("one room took two conversations");
}

/** The session is alone in the room and manages it, so leaving deletes it, and
 * the listing makes it again. */
async function joinListing(tab: Page): Promise<void> {
	await leaveRoom(tab, "annex");
	await openListing(tab);
	await sayIn(tab, "annex-here", "through the listing");
	await leaveRoom(tab, "annex-here");
}

export async function runPeeringScene(
	tab: Page,
	peeringSwiss: string,
	foreignLocator: string,
): Promise<void> {
	await joinForeignRoom(tab, foreignLocator);
	await takePeering(tab, peeringSwiss);
	await openPeeringPane(tab);

	const options = await tab.evaluate(() =>
		[...document.querySelectorAll("#peeringSource option")].map((opt) => ({
			text: opt.textContent ?? "",
			value: (opt as HTMLOptionElement).value,
		}))
	);
	const annex = options.find((option) => option.text.includes("annex"));
	if (annex == null) fail(`the peering form did not offer the foreign room: ${JSON.stringify(options)}`);
	await tab.selectOption("#peeringSource", annex.value);
	await tab.waitForFunction(() =>
		(document.getElementById("peeringName") as HTMLInputElement | null)?.value === "annex"
	)
		.catch(() => fail("selecting the persisted annex room did not prefill its publication name"));

	// Opening a room in the sidebar would drop a name typed over the offered one.
	await tab.fill("#peeringName", "annex-elsewhere");
	await namedRoomRow(tab, "annex").locator(".room-open").click();
	await tab.click("#settingsUnsavedKeep", { timeout: 10_000 })
		.catch(() => fail("a room in the sidebar did not ask over a typed peering name"));
	if (await tab.inputValue("#peeringName") !== "annex-elsewhere") fail("staying lost the peering name");

	// The submitted controls, not a lagging rendered-state closure, decide the
	// publication. The exact row proves the type-and-immediately-press path.
	await publish(tab, annex.value);
	await tab.waitForSelector('#peeringList li[data-phase="live"]', { timeout: 30_000 })
		.catch(() => fail("the publication did not land a live row"));
	const published = await tab.evaluate(() => {
		const row = document.querySelector("#peeringList li");
		return {
			name: row?.querySelector(".entry-name")?.textContent ?? "",
			// The row says where the room came from in its own voice, under the
			// name: "from <directory>", with nothing set in code type.
			source: row?.querySelector(".entry-meta")?.textContent ?? "",
		};
	});
	if (published.name !== "annex-here" || !published.source.startsWith("from ")) {
		fail(`the publication row does not carry its name and source: ${JSON.stringify(published)}`);
	}

	await openHeldRoom(tab);

	// Dropping the capability releases its local lease. The focused server test
	// proves that release is not revoke; this browser scene owns the visible drop
	// and the publisher-session cleanup on reload below.
	await dropCapability(tab);

	// Reload ends the publisher Session, which is the server's cleanup backstop.
	// Rejoin the source, take the capability, and publish the exact name again;
	// successful reuse is the externally visible proof that teardown retired it.
	await tab.reload();
	await tab.waitForSelector("#settingsBtn", { timeout: 30_000 });
	await joinForeignRoom(tab, foreignLocator);
	await takePeering(tab, peeringSwiss);
	await openPeeringPane(tab);
	await publish(tab, annex.value);
	await tab.waitForSelector('#peeringList li[data-phase="live"]', { timeout: 30_000 })
		.catch(() => fail("publisher disconnect did not free the foreign listing's exact name"));

	await joinListing(tab);
	await tab.click("#settingsBtn");
	await tab.click("#opsBtn");

	// The row's own explicit act removes discovery immediately.
	await tab.click("#peeringList li button");
	await tab.click('#peeringList li [id^="peeringRevoke-"]');
	await tab.waitForSelector("#peeringList", { state: "detached", timeout: 15_000 })
		.catch(() => fail("revoking the publication did not retire its row"));
	await dropCapability(tab);
	const remembered = await savedCapabilityNames(tab);
	if (remembered.length !== 0) fail(`the peering scene left a secret behind: ${JSON.stringify(remembered)}`);
}
