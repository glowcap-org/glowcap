import { spawnWeb, webPort } from "../support/web_front.ts";
// A reader selects the standalone archive peer in Settings, writes a direct
// message into it, and disappears. A fresh browser profile selects the same
// sturdyref and recovers the line, proving the peer is a member feature rather
// than only a callable service. The first profile also hands the other member a
// read-only facet for exactly their direct conversation; the receiver chooses
// to read it and sees its separate attribution. It does so twice: first from
// its own session's history, with a file and no archive peer chosen, and then
// from the peer.
//
// The first profile writes one line before selecting the peer, so the same
// conversation generation is split across this browser's store and the peer.
// The reopen is the combined view of ADR-0044: both lines stand once, and the
// account divider names both keepers.
//
// The room uses the self-contained TCP relay. The archive uses direct iroh for
// this same-host proof; deployments use discovery-backed iroh so its node-ID
// locator survives endpoint address changes.

import { Buffer } from "node:buffer";
import { type Browser, type BrowserContext, chromium, errors, type Page } from "playwright";
import { establishLocalSession } from "../support/session_setup.ts";
import { reapOwned } from "../support/children.ts";
import { confirmTitleLeave, directOpened } from "../page/harness.ts";
import { namedDirectRow } from "../support/conversation_row.ts";
import { managedSessionText } from "../../lib/text/managed_session.ts";
import { historyKeptByPeer } from "../../lib/text/session_settings.ts";

const ROOT = new URL("../../../../", import.meta.url).pathname;

import { startArchivePeer } from "../support/archive_peer.ts";
import { fail } from "../support/fail.ts";
import { waitForHttp } from "../support/rooms_server.ts";
const ROOM = "archive-room";
const KEPT = "this line outlives the browser that wrote it";
const KEPT_DEVICE = "this line was this browser's account of it";
const KEPT_IMAGE = "kept-in-session.png";
const PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";
const AFTER_PEER = "this still reaches its recipient while the archive is away";

async function announcedArchive(proc: Deno.ChildProcess): Promise<string> {
	const reader = proc.stdout.getReader();
	const decoder = new TextDecoder();
	let buffered = "";
	let done = false;
	let announced: string | null = null;
	try {
		while (!done && announced == null) {
			const chunk = await reader.read();
			done = chunk.done;
			if (done) continue;
			buffered += decoder.decode(chunk.value, { stream: true });
			announced = buffered.match(/ROOMS-ARCHIVE-LISTENING (\S+)/)?.[1] ?? null;
		}
	} finally {
		reader.releaseLock();
	}
	if (announced != null) return announced;
	fail("the archive peer exited without announcing its sturdyref");
}

async function join(browser: Browser, port: number, nick: string): Promise<{ context: BrowserContext; tab: Page }> {
	const context = await browser.newContext();
	const tab = await context.newPage();
	tab.on("pageerror", (error) => console.error(`  [${nick} page error]`, error.message));
	await tab.goto(`http://127.0.0.1:${port}/`);
	await establishLocalSession(tab);
	await tab.fill("#nick", nick);
	await tab.fill("#room", ROOM);
	await tab.click("#joinBtn");
	await tab.waitForSelector("[data-sendable] #line", { timeout: 60_000 });
	return { context, tab };
}

async function chooseArchive(tab: Page, sturdyref: string): Promise<void> {
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#sessionTab");
	await tab.click("#archivePeerOpen");
	await tab.waitForSelector("#archivePeerTitle");
	const historyForm = await tab.evaluate(() => {
		const remember = document.getElementById("rememberArchivePeer");
		const form = document.getElementById("archivePeerForm");
		const card = form?.closest(".modal-card");
		return {
			// Whether messages are kept and where are one box.
			besideHistory: document.querySelector('[aria-labelledby="historyLegend"] #archivePeerOpen') != null,
			sessionOwned: remember === null && (form?.textContent ?? "").includes("session retains"),
			contained: form?.contains(document.getElementById("archivePeerLink")) === true,
			copy: (card?.textContent ?? "") + (document.getElementById("archivePeerLinkHint")?.textContent ?? ""),
		};
	});
	if (!historyForm.besideHistory) fail("the archive peer is not chosen under Message history");
	if (!historyForm.sessionOwned || !historyForm.contained) {
		fail(`the archive choice is not one design-system form: ${JSON.stringify(historyForm)}`);
	}
	// Case-folded: the claim is that the copy names what this peer is and what
	// the link lets its holder do, in everyday words rather than protocol
	// vocabulary, not that it opens either sentence in lower case.
	const explained = historyForm.copy.toLowerCase();
	if (!explained.includes("separate glowcap peer") || !explained.includes("read and write the archive")) {
		fail(`the archive peer explanation does not name its role and authority: ${JSON.stringify(historyForm.copy)}`);
	}
	await tab.fill("#archivePeerLink", sturdyref);
	await tab.click('#archivePeerForm button:has-text("Use archive peer")');
	await tab.waitForSelector("#archivePeerTaken")
		.catch(() => fail("taking an archive peer never said it went through"));
	await tab.locator(".archive-peer-modal").getByRole("button", { name: "Close" }).click();
	await tab.locator("#historyWhere", { hasText: historyKeptByPeer }).waitFor({ timeout: 30_000 }).catch(async () => {
		const panel = await tab.textContent("#sessionPanel").catch(() => "?");
		fail(`Settings did not connect the archive peer: ${JSON.stringify(panel)}`);
	});
	await tab.click("#settingsClose");
	await tab.waitForSelector("#settingsTitle", { state: "hidden" });
}

async function openDm(tab: Page, nick: string): Promise<void> {
	const button = tab.locator(`#members li:has-text("${nick}") button.dm-btn`);
	if (!await button.isVisible().catch(() => false)) await tab.click("#roomsRailToggle").catch(() => {});
	await button.waitFor({ state: "visible", timeout: 60_000 });
	await button.click();
	await directOpened(tab, nick, 15_000);
}

async function send(tab: Page, text: string): Promise<void> {
	await tab.fill("#line", text);
	await tab.press("#line", "Enter");
}

async function see(tab: Page, text: string, who: string): Promise<void> {
	await tab.locator(`.bubble:has-text("${text}")`).last().waitFor({ state: "visible", timeout: 30_000 }).catch(() =>
		fail(`${who} did not see ${JSON.stringify(text)}`)
	);
}

// Handing history over is a form, so it is a card of its own behind the door
// on the conversation card.
async function openArchive(page: Page): Promise<void> {
	await page.click("#roomAbout");
	await page.click("#convcardArchiveOpen");
	await page.waitForSelector(".archive-history-modal", { timeout: 30_000 });
}

async function closeArchive(page: Page): Promise<void> {
	await page.locator(".archive-history-modal").getByRole("button", { name: "Close" }).click();
	await page.waitForSelector(".archive-history-modal", { state: "detached", timeout: 30_000 });
	await page.click("#convcardClose");
}

/** Alice hands Bob her account of their conversation, and Bob reads it.
 * `text` is a line he already has live, so it then stands twice. */
async function shareAndRead(from: Page, to: Page, text: string): Promise<void> {
	await openArchive(from);
	await from.click("#convcardShareArchive");
	await from.waitForSelector('#convcardArchiveSaid:has-text("Shared with archive-bob")', { timeout: 30_000 });
	await closeArchive(from);
	await openArchive(to);
	await to.waitForSelector('.archive-share-offer:has-text("archive-alice")', { timeout: 30_000 });
	await to.click(".archive-share-read");
	await to.waitForSelector('.sys-line:has-text("Earlier messages archive-alice shared from their archive")', {
		timeout: 30_000,
	});
	await to.locator(`.bubble:has-text("${text}")`).nth(1).waitFor({ timeout: 30_000 });
	await to.waitForSelector(".archive-share-offer", { state: "detached", timeout: 30_000 });
	await closeArchive(to);
}

const deadline = setTimeout(() => fail("archive browser proof timed out after 120s"), 120_000);
const state = await Deno.makeTempDir();
const archive = startArchivePeer(state, ["--reachability=direct"], "inherit");
const front = spawnWeb({
	args: ["--transport=tcp", "0"],
	cwd: ROOT,
	stdout: "piped",
	stderr: "inherit",
});
const httpPort = await webPort(front);

let browser: Browser | null = null;
try {
	const [sturdyref] = await Promise.all([announcedArchive(archive), waitForHttp(httpPort)]);
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const alice = await join(browser, httpPort, "archive-alice");
	const bob = await join(browser, httpPort, "archive-bob");
	// Written before any peer selection, this line is the device store's account
	// of the conversation the peer is about to start recording too. The direct
	// button waits for Bob's registration rather than navigating away from a
	// members list that has not drawn him yet. The conversation stays open
	// across the selection change, so both writes share one generation.
	const firstDm = alice.tab.locator('#members li:has-text("archive-bob") button.dm-btn');
	await firstDm.waitFor({ state: "visible", timeout: 90_000 });
	await firstDm.click();
	await directOpened(alice.tab, "archive-bob", 15_000);
	await send(alice.tab, KEPT_DEVICE);
	await see(alice.tab, KEPT_DEVICE, "Alice before archive selection");
	await alice.tab.setInputFiles("#filePick", {
		name: KEPT_IMAGE,
		mimeType: "image/png",
		buffer: Buffer.from(Uint8Array.fromBase64(PNG)),
	});
	await alice.tab.click("#sendBtn");
	await openDm(bob.tab, "archive-alice");
	const images = bob.tab.locator(`.bubble .attach-image img[alt="${KEPT_IMAGE}"]`);
	await images.first().waitFor({ timeout: 30_000 });
	// With no archive peer chosen, Alice's own session answers for her history.
	// Bob draws the file a second time, from the account she shared.
	await shareAndRead(alice.tab, bob.tab, KEPT_DEVICE);
	await images.nth(1).scrollIntoViewIfNeeded();
	await bob.tab.waitForFunction(
		(alt) =>
			[...document.querySelectorAll<HTMLImageElement>(".bubble .attach-image img")]
				.filter((image) => image.alt === alt && image.naturalWidth > 0).length === 2,
		KEPT_IMAGE,
		{ timeout: 30_000 },
	).catch(() => fail("a session's own history did not share its file"));
	await chooseArchive(alice.tab, sturdyref);
	await alice.tab.waitForSelector("[data-sendable] #line", { timeout: 15_000 });
	await send(alice.tab, KEPT);
	await see(bob.tab, KEPT, "Bob");

	// The selected peer, not the browser's fallback store, mints a read-only
	// occurrence scoped to this line. Bob holds it only as a visible offer until
	// choosing to read, then the page returns it and attributes Alice's account
	// separately from live traffic.
	await shareAndRead(alice.tab, bob.tab, KEPT);

	// Another offer exercises the other custody exit: the recipient can return
	// the imported occurrence without disclosing its records.
	await openArchive(alice.tab);
	await alice.tab.click("#convcardShareArchive");
	await openArchive(bob.tab);
	await bob.tab.waitForSelector('.archive-share-offer:has-text("archive-alice")', { timeout: 30_000 });
	await bob.tab.click(".archive-share-drop");
	// Letting go of what somebody handed over asks first, the way the room
	// card's other two Discards do.
	await bob.tab.locator(".archive-share-offer").getByRole("button", { name: "Discard", exact: true }).click();
	await bob.tab.waitForSelector(".archive-share-offer", { state: "detached", timeout: 30_000 });
	await closeArchive(bob.tab);
	await closeArchive(alice.tab);

	// Reopening forces Alice to read the record back through the peer before her
	// first profile disappears, so the proof never races a fire-and-forget put.
	await confirmTitleLeave(alice.tab);
	await openDm(alice.tab, "archive-bob");
	await alice.tab.waitForSelector(`.sys-line:has-text("from the archive peer")`, {
		timeout: 30_000,
	}).catch(async () =>
		fail(
			`the archive read did not identify peer custody: ${
				JSON.stringify(
					await alice.tab.locator('.sys-line:has-text("Messages above")').allTextContents(),
				)
			}`,
		)
	);
	await see(alice.tab, KEPT, "Alice's first profile");
	// The combined read: the device-kept line stands beside the peer-kept one,
	// each exactly once, under one divider naming both keepers (ADR-0044).
	await see(alice.tab, KEPT_DEVICE, "Alice's device-kept line");
	const dividers = await alice.tab.locator('.sys-line:has-text("Messages above")').allTextContents();
	const combined = dividers.filter((text) => text.includes("from the archive peer"));
	if (combined.length !== 1 || !combined[0].includes("and are saved on this device")) {
		fail(`the split generation's divider did not name both keepers: ${JSON.stringify(dividers)}`);
	}
	for (const text of [KEPT, KEPT_DEVICE]) {
		const shown = await alice.tab.locator(`.bubble:has-text("${text}")`).count();
		if (shown !== 1) fail(`a combined account showed ${JSON.stringify(text)} ${shown} times`);
	}
	await alice.context.close();

	const returned = await join(browser, httpPort, "archive-returned");
	const archivePeer = new URL(sturdyref).hostname;
	const dialsArchive = (socket: { url(): string }): boolean => {
		const target = new URL(socket.url()).searchParams.get("target");
		return target !== null && new URL(target).hostname === archivePeer;
	};
	let archiveDials = 0;
	returned.tab.on("websocket", (socket) => {
		if (dialsArchive(socket)) archiveDials += 1;
	});
	const initialDial = returned.tab.waitForEvent("websocket", { predicate: dialsArchive, timeout: 30_000 });
	await Promise.all([initialDial, chooseArchive(returned.tab, sturdyref)]);
	await openDm(returned.tab, "archive-bob");
	await returned.tab.waitForSelector(`.sys-line:has-text("from the archive peer")`, {
		timeout: 30_000,
	});
	await see(returned.tab, KEPT, "Alice's fresh profile");
	// A fresh profile's device store holds nothing, so the combined read shows
	// the peer's account only: the first profile's device line stays behind.
	if (await returned.tab.locator(`.bubble:has-text("${KEPT_DEVICE}")`).count() !== 0) {
		fail("a fresh profile showed the first profile's device-only account");
	}

	// A selected peer going away is a visible recording failure, never a reason
	// to fork the member's history into this fresh profile. Sending still belongs
	// to the direct session and must continue independently.
	const afterArchiveEnds = returned.tab.locator(".toast").filter({ hasText: managedSessionText.archiveUnavailable });
	if (await afterArchiveEnds.isVisible()) fail("the selected archive peer was unavailable before shutdown");
	const dialsBeforeShutdown = archiveDials;
	const notice = afterArchiveEnds.waitFor({
		state: "visible",
		timeout: 30_000,
	}).catch(async () =>
		fail(
			`the page did not report that its selected archive peer became unavailable: ${
				JSON.stringify(
					await returned.tab.locator(".toast").allTextContents(),
				)
			}`,
		)
	);
	archive.kill("SIGTERM");
	const [archiveExit] = await Promise.all([archive.status, notice]);
	if (!archiveExit.success) fail(`the archive peer did not stop cleanly: ${JSON.stringify(archiveExit)}`);
	// Observe a quiet turn without a new workspace operation. The initial
	// dial above proves that the predicate sees this browser's archive route.
	await returned.tab.waitForEvent("websocket", { predicate: dialsArchive, timeout: 1_000 }).catch((error) => {
		if (!(error instanceof errors.TimeoutError)) throw error;
	});
	if (archiveDials !== dialsBeforeShutdown) fail("the archive disconnect immediately started a new dial");
	await send(returned.tab, AFTER_PEER);
	const incoming = namedDirectRow(bob.tab, "archive-returned").locator(".dm-open");
	await incoming.waitFor({ state: "visible", timeout: 30_000 }).catch(() =>
		fail("Bob did not receive a direct line from the returning profile")
	);
	await incoming.click();
	await see(bob.tab, AFTER_PEER, "Bob after the archive stopped");

	console.log(
		"PASS: a browser shared text and a picture from its own session's history, selected a durable iroh archive peer, handed one direct-line facet over explicitly, read one split generation back as a single account under both keepers, recovered history in a fresh profile, and declined archive writes visibly without interrupting delivery when the peer stopped",
	);
} finally {
	clearTimeout(deadline);
	if (browser !== null) await browser.close().catch(() => {});
	await reapOwned();
	await Deno.remove(state, { recursive: true }).catch(() => {});
}
Deno.exit(0);
