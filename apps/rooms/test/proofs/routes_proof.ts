import { spawnWeb, webPort } from "../support/web_front.ts";
/// <reference lib="dom" />
// The page's address, and what standing at one means.
//
// A conversation the reader is in has an address, so it can be sent to
// somebody, bookmarked, or returned to with the browser's own back button.
// That makes the address a second way of saying what the store already says,
// and the whole risk is the two disagreeing: an address that opens the wrong
// place, a conversation that never reaches the address bar, a back button
// that walks somewhere the page is not.
//
// So this drives the disagreements rather than the feature:
//
//   1. A cold deep link at /room/<name> arrives with that room named, and
//      joining leaves the address where it already was.
//   2. Opening a second room writes its address, and back and forward walk
//      between the two, the view and the address together, never one
//      without the other.
//      Over words typed on a card of the open room, Back asks first: keeping
//      them stays in that room, and discarding them goes.
//   3. Following an address never rearranges the furniture. The rail is the
//      reader's, not the link's, so navigating with it closed leaves it
//      closed and navigating with it open leaves it open.
//   4. A private room's key never reaches the address: its link carries the
//      label alone, so it reopens the held conversation in this tab and is
//      an ordinary join card to a tab that was never handed the room.
//   5. The card standing in for a link is a gate on it, so its fields answer
//      that link rather than whatever this browser used last, and asking for
//      the card with nothing named still offers what was used last.
//   6. An address nothing answers folds back to the front.
//   7. A refused room nickname remains the reader's choice, offers a deliberate
//      alternative, and a roster already held can offer that alternative live.
//   8. An empty nickname field promises the connected directory's granted
//      name, and joining through that promise uses it.
//
// Needs deno, the wasm module (`zig build wasm-host`), the installed archives
// (rooms-web's room server is the Rust process), and a Playwright Chromium.
// Run: `zig build rooms-web-routes`.

import { type Browser, chromium, type Page } from "playwright";
import { lateOpenings, reloadedAtFront } from "../scenes/late_openings.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { reapOwned } from "../support/children.ts";
import { waitForHttp } from "../support/rooms_server.ts";
import { fail } from "../support/fail.ts";
import { joinOpenRoom } from "../../lib/text/join.ts";
import { memberProfileText } from "../../lib/text/member_card.ts";
import { holdingsOpenRoomControls } from "../../lib/text/session_settings.ts";

const ROOT = new URL("../../../../", import.meta.url).pathname;
const FIRST = "arrivals";
const SECOND = "departures";
const PRIVATE = "backroom";
/** The fields a move of the page drops, each with the presses that reach it. */
const REASON = ".standing-why input";
const DROPPED: { what: string; field: string; reach: string[]; card?: true }[] = [
	{
		what: "a moderator link",
		field: "#convcardStewardTake",
		reach: ["#roomAbout", "#convcardCapabilitiesTab"],
		card: true,
	},
	{
		what: "an archive peer",
		field: "#convcardArchivePeer",
		reach: ["#roomAbout", "#convcardArchiveOpen"],
		card: true,
	},
	{ what: "an away reason on the card", field: REASON, reach: ["#roomAbout", "#convcardStanding"], card: true },
	{ what: "an away reason in the header", field: REASON, reach: ["#roomStanding"] },
];
const NICK_CHOICE = "nick-choice";

function watch(tab: Page, who: string): void {
	tab.on("pageerror", (error) => console.error(`  [${who} page error]`, error.message));
	tab.on("console", (message) => {
		if (message.type() === "error") console.error(`  [${who} console.error]`, message.text());
	});
}

/** Where the page says it is: the path plus whatever the address carries. */
function addressOf(tab: Page): Promise<string> {
	return tab.evaluate(() => location.pathname + location.search + location.hash);
}

/** Whether the rail is showing, as a reader sees it rather than as a field. */
function railShown(tab: Page): Promise<boolean> {
	return tab.evaluate(() => !document.querySelector(".app")?.classList.contains("rooms-hidden"));
}

/** The room the conversation column is showing, from the title the page
 * stamps, the one place the view's own answer is readable as text. */
async function showing(tab: Page): Promise<string> {
	return (await tab.title()).replace(" · glowcap rooms", "").replace(/^\(\d+\)\s*/, "");
}

const deadline = setTimeout(() => fail("web-routes scenario timed out after 180s"), 180_000);

const front = spawnWeb({
	args: ["--transport=tcp", "0"],
	cwd: ROOT,
	stdout: "piped",
	stderr: "inherit",
});
const httpPort = await webPort(front);

let browser: Browser | null = null;
try {
	await waitForHttp(httpPort);
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const tab = await (await browser.newContext()).newPage();
	watch(tab, "reader");

	// ── A link names where to stand ──────────────────────────────────────
	await tab.goto(`http://127.0.0.1:${httpPort}/room/${FIRST}`);
	await establishLocalSession(tab);
	await tab.waitForSelector("#boot", { state: "detached", timeout: 60_000 })
		.catch(() => fail("the page never left its opening screen at a room address"));
	await tab.waitForFunction(
		(room) => (document.querySelector("#room") as HTMLInputElement | null)?.value === room,
		FIRST,
		{ timeout: 30_000 },
	).catch(() => fail("a cold room link did not arrive with that room named"));
	await tab.fill("#nick", "ada");
	await tab.click("#joinBtn");
	await tab.waitForSelector("[data-sendable] #line", { timeout: 60_000 })
		.catch(() => fail("the room named by the link never opened"));
	if (await addressOf(tab) !== `/room/${FIRST}`) {
		fail(`joining moved the address to ${await addressOf(tab)}`);
	}

	// ── Opening writes the address; back and forward walk it ─────────────
	await tab.click("#newRoomBtn");
	await tab.fill("#newRoomInput", SECOND);
	await tab.press("#newRoomInput", "Enter");
	await tab.waitForFunction(
		(room) => location.pathname === `/room/${room}` && document.title.includes(`#${room}`),
		SECOND,
		{ timeout: 30_000 },
	).catch(async () => fail(`opening a second room left the address at ${await addressOf(tab)}`));

	await tab.goBack();
	await tab.waitForFunction(
		(room) => location.pathname === `/room/${room}` && document.title.includes(`#${room}`),
		FIRST,
		{ timeout: 30_000 },
	).catch(async () => fail(`back landed at ${await addressOf(tab)} showing "${await showing(tab)}"`));
	await tab.goForward();
	await tab.waitForFunction(
		(room) => location.pathname === `/room/${room}` && document.title.includes(`#${room}`),
		SECOND,
		{ timeout: 30_000 },
	).catch(async () => fail(`forward landed at ${await addressOf(tab)} showing "${await showing(tab)}"`));

	// ── The rail is the reader's, not the link's ─────────────────────────
	// Navigation must not rearrange the furniture: whatever the reader left
	// the rail doing, following an address leaves it doing.
	// The same mark closes and reopens it.
	await tab.click("#roomsRailToggle");
	await tab.waitForFunction(
		() => document.querySelector(".app")?.classList.contains("rooms-hidden") === true,
		undefined,
		{ timeout: 10_000 },
	).catch(() => fail("the rail did not close when its control was pressed"));
	await tab.goBack();
	await tab.waitForFunction(
		(room) => document.title.includes(`#${room}`),
		FIRST,
		{ timeout: 30_000 },
	).catch(() => fail("back did not reach the first room with the rail closed"));
	if (await railShown(tab)) fail("following an address opened the rail the reader had closed");
	await tab.click("#roomsRailToggle");
	await tab.waitForFunction(
		() => document.querySelector(".app")?.classList.contains("rooms-hidden") === false,
		undefined,
		{ timeout: 10_000 },
	).catch(() => fail("the rail did not open when the conversation's mark was pressed"));
	await tab.goForward();
	await tab.waitForFunction(
		(room) => document.title.includes(`#${room}`),
		SECOND,
		{ timeout: 30_000 },
	).catch(() => fail("forward did not reach the second room with the rail open"));
	if (!await railShown(tab)) fail("following an address closed the rail the reader had open");

	// ── Back asks before it drops words typed on the room's card ─────────
	const words = "Keeps the departures board";
	const inRoom = (room: string) =>
		tab.waitForFunction(
			(name) => location.pathname === `/room/${name}` && document.title.includes(`#${name}`),
			room,
			{ timeout: 10_000 },
		);
	const closeCards = async () => {
		while (await tab.locator("dialog[open]").count() > 0) {
			const cards = await tab.locator("dialog[open]").count();
			await tab.keyboard.press("Escape");
			await tab.waitForFunction((had) => document.querySelectorAll("dialog[open]").length < had, cards);
		}
	};
	for (const { what, field, reach, card } of DROPPED) {
		for (const press of reach) await tab.click(press);
		await tab.fill(field, words);
		await tab.evaluate(() => history.back());
		await tab.click("#settingsUnsavedKeep", { timeout: 10_000 })
			.catch(() => fail(`back did not ask before dropping ${what}`));
		await tab.locator("#settingsUnsavedKeep").waitFor({ state: "detached" });
		await inRoom(SECOND).catch(async () => fail(`keeping the words left the page at ${await addressOf(tab)}`));
		if (await tab.inputValue(field) !== words) fail(`keeping the words lost ${what}`);
		// Closing the card they stand on drops them too, and keeping them turns
		// back to their tab.
		if (card) {
			const other = what === DROPPED[0].what ? "#convcardAboutTab" : "#convcardCapabilitiesTab";
			await tab.locator(other).dispatchEvent("click");
			await tab.locator("#convcardClose").dispatchEvent("click");
			await tab.click("#settingsUnsavedKeep", { timeout: 10_000 })
				.catch(() => fail(`closing the card did not ask before dropping ${what}`));
			await tab.locator("#settingsUnsavedKeep").waitFor({ state: "detached" });
			await tab.waitForSelector(field).catch(() => fail(`keeping the words did not show ${what}`));
		}
		await tab.evaluate(() => history.back());
		await tab.click("#settingsUnsavedDiscard", { timeout: 10_000 })
			.catch(() => fail("a second back did not ask again"));
		await inRoom(FIRST).catch(async () => fail(`discarding the words left the page at ${await addressOf(tab)}`));
		await closeCards();
		await tab.evaluate(() => history.forward());
		await inRoom(SECOND).catch(async () => fail(`with nothing typed, forward stayed at ${await addressOf(tab)}`));
	}
	// Two Backs at once leave the address and the page together, whichever way
	// they are answered. The router alone takes the second for its own undoing.
	const steward = DROPPED[0];
	const stands = () => tab.evaluate(() => history.state.idx as number);
	const stood = await stands();
	for (const answer of ["#settingsUnsavedKeep", "#settingsUnsavedDiscard"]) {
		await closeCards();
		for (const press of steward.reach) await tab.click(press);
		await tab.fill(steward.field, words);
		await tab.evaluate(() => {
			history.back();
			history.back();
		});
		await tab.click(answer);
		if (answer === "#settingsUnsavedKeep") {
			await tab.waitForFunction((at) => history.state.idx === at, stood)
				.catch(async () => fail(`two quick backs left the address at ${await addressOf(tab)}`));
			await inRoom(SECOND);
			if (await tab.inputValue(steward.field) !== words) fail("two quick backs lost the words");
			await tab.fill(steward.field, "");
		}
	}
	await inRoom(FIRST).catch(async () => fail(`discarding after two quick backs stood at ${await addressOf(tab)}`));
	await closeCards();
	await tab.evaluate(() => history.forward());
	await inRoom(SECOND);
	// Words in a menu or a form that has closed are still there to lose.
	await closeCards();
	const [, archive, , header] = DROPPED;
	await tab.click(header.reach[0]);
	await tab.fill(REASON, words);
	await tab.locator("#roomList").getByText(FIRST, { exact: true }).click();
	await tab.click("#settingsUnsavedKeep").catch(() => fail("a room in the sidebar dropped an away reason unasked"));
	await tab.locator("#settingsUnsavedKeep").waitFor({ state: "detached" });
	if (await tab.inputValue(REASON) !== words) fail("keeping an away reason did not show it");
	await inRoom(SECOND);
	// The row of the room on the page goes nowhere, so it asks nothing.
	await tab.locator("#roomList").getByText(SECOND, { exact: true }).click();
	if (await tab.locator("#settingsUnsavedKeep").count() > 0) fail("the open room's own row asked");
	// Answered, the front page link is a step of its own that Back returns over.
	// The card it shows still holds the link that opened this tab, and the front
	// keeps its own address over it.
	await tab.click(".wordmark-link");
	await tab.click("#settingsUnsavedDiscard").catch(() => fail("the front page link dropped an away reason unasked"));
	await tab.waitForSelector("#joinForm");
	await tab.waitForFunction(() => location.pathname === "/")
		.catch(async () => fail(`the front page link stood at ${await addressOf(tab)}`));
	await tab.evaluate(() => history.back());
	await inRoom(SECOND).catch(async () => fail(`Back from the front page stood at ${await addressOf(tab)}`));
	// With nothing typed it is the same step.
	await tab.click(".wordmark-link");
	await reloadedAtFront(tab, SECOND);
	await tab.evaluate(() => history.back());
	await inRoom(SECOND).catch(async () => fail(`Back over an unasked front page stood at ${await addressOf(tab)}`));
	await tab.click(header.reach[0]);
	await tab.fill(REASON, words);
	await tab.keyboard.press("Escape");
	await tab.click(header.reach[0]);
	if (await tab.inputValue(REASON) !== words) fail("closing the menu lost the away reason");
	await tab.fill(REASON, "");
	await tab.keyboard.press("Escape");
	for (const press of archive.reach) await tab.click(press);
	await tab.fill(archive.field, words);
	await tab.keyboard.press("Escape");
	await tab.locator(archive.field).waitFor({ state: "detached" });
	await tab.click("#convcardClose");
	await tab.click("#settingsUnsavedKeep").catch(() => fail("a card dropped an archive peer whose form had closed"));
	await tab.locator("#settingsUnsavedKeep").waitFor({ state: "detached" });
	if (await tab.inputValue(archive.field) !== words) fail("keeping an archive peer did not show it");
	await tab.keyboard.press("Escape");
	await tab.click("#convcardClose");
	await tab.click("#settingsUnsavedDiscard");
	await tab.waitForFunction((opener) => document.activeElement?.matches(opener), archive.reach[0])
		.catch(() => fail("discarding with the card did not return focus to what opened it"));
	for (const press of archive.reach) await tab.click(press);
	await tab.fill(archive.field, words);
	await tab.keyboard.press("Escape");
	await tab.locator(archive.field).waitFor({ state: "detached" });
	await tab.evaluate(() => history.back());
	await tab.click("#settingsUnsavedDiscard").catch(() => fail("back dropped an archive peer whose form had closed"));
	await inRoom(FIRST);
	await closeCards();
	await tab.evaluate(() => history.forward());
	await inRoom(SECOND);
	// A member's card stays open over the move with its words, so nothing asks.
	const introduction = tab.locator("#roomProfileAbout");
	await tab.locator("#members button", { hasText: "ada" }).first().click();
	await tab.getByRole("button", { name: memberProfileText.add, exact: true }).click();
	await introduction.fill(words);
	await tab.evaluate(() => history.back());
	await inRoom(FIRST).catch(() => fail("back was held over an introduction it does not drop"));
	if (await introduction.inputValue() !== words) fail("back dropped a half-written introduction");
	await introduction.fill("");
	await closeCards();
	await tab.evaluate(() => history.forward());
	await inRoom(SECOND);
	// A directory's page is a move like any other.
	await tab.click("#roomAbout");
	await tab.click("#convcardAboutTab");
	await tab.click("#convcardDir");
	await tab.waitForFunction(() => location.pathname === "/directory");
	await tab.locator("#roomList").getByText(SECOND, { exact: true }).click();
	await inRoom(SECOND);
	await tab.locator("#members button", { hasText: "ada" }).first().click();
	await tab.getByRole("button", { name: memberProfileText.add, exact: true }).click();
	await introduction.fill(words);
	await tab.evaluate(() => history.back());
	await tab.waitForFunction(() => location.pathname === "/directory")
		.catch(() => fail("back to a directory was held over an introduction it does not drop"));
	if (await introduction.count() === 0 || await introduction.inputValue() !== words) {
		fail("back to a directory dropped a half-written introduction");
	}
	await introduction.fill("");
	await closeCards();
	await tab.evaluate(() => history.forward());
	await inRoom(SECOND);

	await lateOpenings(tab, front.pid, inRoom);

	// ── A private room's key is not in its address ───────────────────────
	await tab.click("#newRoomBtn");
	await tab.fill("#newRoomInput", PRIVATE);
	// Open, moderated, private: two presses to reach the one whose key must stay
	// out of the address.
	await tab.click(".newroom-private");
	await tab.click(".newroom-private");
	await tab.press("#newRoomInput", "Enter");
	await tab.waitForFunction(
		(label) => document.title.includes(label),
		PRIVATE,
		{ timeout: 30_000 },
	).catch(() => fail("the private room never opened"));
	// Privacy is what the room's policy says, and the policy arrives after the
	// room opens. The address must settle on the private form once it does.
	await tab.waitForFunction(
		(room) =>
			location.pathname === `/room/${room}` && new URLSearchParams(location.hash.slice(1)).get("private") === "1",
		PRIVATE,
		{ timeout: 15_000 },
	).catch(async () => fail(`a private room's address is ${await addressOf(tab)}`));
	const privateAddress = await addressOf(tab);
	// Settings opens a saved room's controls over that room, so it asks before
	// it leaves this one.
	await tab.locator("#roomList").getByText(FIRST, { exact: true }).click();
	await inRoom(FIRST);
	await tab.click(header.reach[0]);
	await tab.fill(REASON, words);
	await tab.keyboard.press("Escape");
	const openPrivate = async () => {
		await tab.locator("#holdingsPanel li", { hasText: PRIVATE })
			.getByRole("button", { name: holdingsOpenRoomControls }).click();
	};
	await tab.click("#settingsBtn");
	await tab.click("#holdingsTab");
	await openPrivate();
	await tab.click("#settingsUnsavedKeep", { timeout: 10_000 })
		.catch(() => fail("opening a room from Settings dropped an away reason unasked"));
	await tab.locator("#settingsUnsavedKeep").waitFor({ state: "detached" });
	await inRoom(FIRST).catch(async () => fail(`staying in Settings moved the page to ${await addressOf(tab)}`));
	await openPrivate();
	await tab.click("#settingsUnsavedDiscard");
	await tab.waitForFunction((name) => document.title.includes(name), PRIVATE, { timeout: 10_000 })
		.catch(async () => fail(`discarding in Settings left "${await showing(tab)}" open`));
	await tab.waitForSelector("#convcardClose");
	await closeCards();
	// Its key is the whole authority to it, so nothing resembling one may be
	// in the address a reader could paste anywhere.
	const key = await tab.evaluate(() => {
		const rows = [...document.querySelectorAll("#roomList li")];
		return rows.length > 0 ? rows.length : 0;
	});
	if (key === 0) fail("the rail lost its rooms");
	if (/[0-9a-f]{16,}/i.test(privateAddress)) {
		fail(`a private room's address carries something key-shaped: ${privateAddress}`);
	}
	// A tab that was never handed the room gets the ordinary join card, not
	// somebody else's private room.
	const stranger = await (await browser.newContext()).newPage();
	watch(stranger, "stranger");
	await stranger.goto(`http://127.0.0.1:${httpPort}${privateAddress}`);
	await establishLocalSession(stranger);
	await stranger.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await stranger.waitForSelector("#joinBtn", { timeout: 30_000 })
		.catch(() => fail("a private room's link did not degrade to the join card"));
	const strangerRoom = await stranger.evaluate(() =>
		(document.querySelector("#room") as HTMLInputElement | null)?.value ?? ""
	);
	if (strangerRoom === PRIVATE) {
		fail("a private room's link offered its label as a room to join");
	}
	await stranger.close();

	// ── A gate reflects what it gates ────────────────────────────────────
	// The card standing in for a room link is a gate on that link, so every
	// field it holds has to answer it. A returning reader arrives with a
	// directory they used before, and the link says nothing about it out loud;
	// it only names a room here, which can mean this directory and nothing
	// else. Silence there would let the earlier address stand, so a link to a
	// room on this page would offer to join it somewhere the link never mentioned.
	//
	// The same tab then asks for the card with nothing named, which is where
	// the remembered address is the right answer. Both halves are driven,
	// because a fix that stopped offering anything would pass the first
	// on its own.
	const returning = await browser.newContext();
	await returning.addInitScript(() => {
		localStorage.setItem(
			"rooms.view-preferences",
			JSON.stringify({
				notifyOn: false,
				railOpen: true,
				rosterOpen: true,
				settingsTab: "session",
				opsPane: "listeners",
				remembered: { address: "ocapn://elsewhereelsewhere.iroh", room: "lobby", nick: "ada" },
			}),
		);
	});
	const back = await returning.newPage();
	watch(back, "returning");
	await back.goto(`http://127.0.0.1:${httpPort}/room/${FIRST}`);
	await establishLocalSession(back);
	await back.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await back.waitForFunction(
		(room) => (document.querySelector("#room") as HTMLInputElement | null)?.value === room,
		FIRST,
		{ timeout: 30_000 },
	).catch(() => fail("a room link did not name its room over a remembered one"));
	const gatedAt = await back.evaluate(() =>
		(document.querySelector("#joinAddressField") as HTMLInputElement | null)?.value
	);
	if (gatedAt !== "") {
		fail(`the gate on a room here offered another directory: ${gatedAt}`);
	}
	const gatedAs = await back.evaluate(() => ({
		value: (document.querySelector("#nick") as HTMLInputElement | null)?.value,
		placeholder: (document.querySelector("#nick") as HTMLInputElement | null)?.placeholder,
	}));
	if (gatedAs.value !== "" || gatedAs.placeholder !== "") {
		fail(`a stale remembered nickname displaced the directory's current offer: ${JSON.stringify(gatedAs)}`);
	}
	// And it says so once, in the line where a card explains itself, rather
	// than annotating each field it filled.
	const gateSays = await back.evaluate(() => document.querySelector("#joinForm .lead")?.textContent ?? "");
	if (!gateSays.includes(`#${FIRST}`) || !gateSays.includes("this page’s directory")) {
		fail(`the gate did not say what it was gating: ${JSON.stringify(gateSays)}`);
	}
	// Nothing named, so what this browser used last is exactly what to offer.
	await back.goto(`http://127.0.0.1:${httpPort}/join`);
	await establishLocalSession(back);
	await back.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await back.waitForFunction(
		() => (document.querySelector("#joinAddressField") as HTMLInputElement | null)?.value !== "",
		undefined,
		{ timeout: 30_000 },
	).catch(() => fail("asking for the card with nothing named forgot the directory last used"));
	const openRoom = await back.evaluate(() => (document.querySelector("#room") as HTMLInputElement | null)?.value);
	if (openRoom !== "lobby") fail(`the card with nothing named offered "${openRoom}" rather than the last room`);
	// Join payloads reach the card and browser history, never the page host.
	const capability = "ocapn://example.iroh/s/join-fragment-secret";
	const requests: string[] = [];
	back.on("request", (request) => requests.push(request.url()));
	const offered = `http://127.0.0.1:${httpPort}/join#` +
		new URLSearchParams({ room: FIRST, address: capability });
	await back.goto(offered);
	await establishLocalSession(back);
	const showsJoin = (room: string) =>
		back.waitForFunction(
			([name, address]) =>
				(document.querySelector("#room") as HTMLInputElement | null)?.value === name &&
				(document.querySelector("#joinAddressField") as HTMLInputElement | null)?.value === address,
			[room, capability],
			{ timeout: 10_000 },
		);
	await showsJoin(FIRST);
	await back.reload();
	await establishLocalSession(back);
	await showsJoin(FIRST);
	await back.evaluate(([room, address]) => {
		location.hash = new URLSearchParams({ room, address }).toString();
	}, [SECOND, capability]);
	await showsJoin(SECOND);
	await back.goBack();
	await showsJoin(FIRST);
	await back.goForward();
	await showsJoin(SECOND);
	if (!requests.includes(`http://127.0.0.1:${httpPort}/join`)) fail("the join request was not observed");
	if (requests.some((url) => url.includes("join-fragment-secret"))) fail("a join capability reached an HTTP request");
	await back.close();
	await returning.close();

	// ── A nickname suggestion is a choice, not a silent rename ───────────
	// Another member establishes the directory's authoritative answer first.
	// Its live registration is enough to reject the same explicit name while it
	// is typed, without sending an intent the room can only refuse later.
	const holderContext = await browser.newContext();
	const holder = await holderContext.newPage();
	watch(holder, "nickname holder");
	await holder.goto(`http://127.0.0.1:${httpPort}/room/${NICK_CHOICE}`);
	await establishLocalSession(holder);
	await holder.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await holder.fill("#nick", "bob");
	await holder.click("#joinBtn");
	await holder.waitForSelector("[data-sendable] #line", { timeout: 60_000 })
		.catch(() => fail("the nickname holder did not enter its room"));
	await holder.locator('#members li:has-text("bob")').waitFor({ timeout: 30_000 })
		.catch(() => fail("the nickname holder's room did not grant bob"));

	await tab.goto(`http://127.0.0.1:${httpPort}/join`);
	await establishLocalSession(tab);
	await tab.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await tab.fill("#room", NICK_CHOICE);
	await tab.waitForSelector("#joinPrivate[aria-disabled=true]", { timeout: 30_000 })
		.catch(() => fail("the joining tab did not receive the holder's live room listing"));
	await tab.fill("#nick", "bob");
	await tab.locator('#joinNickSuggestion:has-text("bob-2")').waitFor({ timeout: 30_000 })
		.catch(async () =>
			fail(
				`a room nickname refusal did not offer bob-2 at the nickname field: ${
					JSON.stringify({
						address: await addressOf(tab),
						nick: await tab.locator("#nick").inputValue().catch(() => null),
						form: await tab.locator("#joinForm").textContent().catch(() => null),
						nickError: await tab.locator("#nickSaid").evaluate((node) => node.outerHTML).catch(() => null),
						holderRoster: await holder.locator("#members").textContent().catch(() => null),
						title: await tab.title(),
					})
				}`,
			)
		);
	if (!(await tab.locator("#joinBtn").isDisabled())) {
		fail("a nickname known to be registered remained submittable");
	}
	if (await tab.inputValue("#nick") !== "bob") {
		fail("live validation silently replaced the unavailable nickname instead of preserving the reader's choice");
	}
	await tab.click("#joinNickSuggestion");
	if (await tab.inputValue("#nick") !== "bob-2") {
		fail("taking the nickname suggestion did not become the field's intent");
	}
	if (await tab.locator("#joinBtn").isDisabled()) {
		fail("taking an available nickname suggestion did not enable Join");
	}
	await tab.click("#joinBtn");
	await tab.waitForSelector("[data-sendable] #line", { timeout: 60_000 })
		.catch(() => fail("the explicitly chosen nickname suggestion did not join"));
	await tab.locator('#members li:has-text("bob-2")').waitFor({ timeout: 30_000 })
		.catch(() => fail("the room did not grant the nickname the reader explicitly chose"));

	// Once this tab is in the room, its name is settled there and the card only
	// opens it.
	await tab.goto(`http://127.0.0.1:${httpPort}/join`);
	await establishLocalSession(tab);
	await tab.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await tab.fill("#room", NICK_CHOICE);
	await tab.waitForSelector("#joinPrivate[aria-disabled=true]", { timeout: 30_000 })
		.catch(() => fail("the reloaded tab did not recognize its held room as live"));
	await tab.locator("#joinBtn").getByText(joinOpenRoom, { exact: true }).waitFor({ timeout: 30_000 })
		.catch(() => fail("the card did not offer to open the room this tab is in"));
	if (await tab.locator("#nick").isEditable()) fail("a room already joined asked for a name again");
	await holder.close();
	await holderContext.close();

	// ── A room can be watched without a name ─────────────────────────────
	// The name the directory granted stands in the field, so joining keeps it.
	// Clearing it leaves only watching, which adds nobody to the roster.
	await tab.goto(`http://127.0.0.1:${httpPort}/join`);
	await establishLocalSession(tab);
	await tab.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await tab.waitForFunction(
		() => (document.querySelector("#nick") as HTMLInputElement | null)?.value === "bob-2",
		undefined,
		{ timeout: 30_000 },
	).catch(async () =>
		fail(`the card offered ${JSON.stringify(await tab.inputValue("#nick"))}, not the granted name`)
	);
	const watcherContext = await browser.newContext();
	const watcher = await watcherContext.newPage();
	watch(watcher, "watcher");
	await watcher.goto(`http://127.0.0.1:${httpPort}/room/${NICK_CHOICE}`);
	await establishLocalSession(watcher);
	await watcher.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await watcher.locator(".join-acts[data-ways=watch] #watchBtn:enabled").click();
	const watchedRoster = watcher.locator('#members li:has-text("bob-2")');
	await watchedRoster.waitFor({ timeout: 60_000 })
		.catch(() => fail("a room watched without a name did not show who is in it"));
	// The nickname's holder closed their page, so their seat stands offline.
	const roster = (await watcher.locator("#members .name").allTextContents()).map((name) => name.trim()).sort();
	if (roster.join() !== "bob,bob-2") fail(`watching changed who is in the room: ${roster.join(", ")}`);
	await watcher.locator("#roomReconnect:enabled").click();
	await watcher.fill("#nameAskNick", "cy");
	await watcher.click("#nameAskTake");
	await watcher.waitForSelector("[data-sendable] #line", { timeout: 60_000 })
		.catch(() => fail("a watcher who chose a name did not join the room"));
	await watcher.locator('#members li:has-text("cy")').waitFor({ timeout: 30_000 })
		.catch(() => fail("a watcher who joined is not on the roster"));
	await watcher.close();
	await watcherContext.close();

	// ── An address nothing answers ───────────────────────────────────────
	await tab.goto(`http://127.0.0.1:${httpPort}/nowhere/at/all`);
	await establishLocalSession(tab);
	await tab.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await tab.waitForFunction(() => location.pathname === "/", undefined, { timeout: 30_000 })
		.catch(async () => fail(`an unanswered address stayed at ${await addressOf(tab)}`));

	console.log(
		"PASS: the rooms page's address is a shareable place to stand — a cold link arrives " +
			"named, opening writes it, back and forward walk it with the view, following one " +
			"never moves the rail, a private room's key stays out of it, a gate reflects what " +
			"it gates rather than what was used last, nickname collisions remain explicit choices, " +
			"a room can be watched without a name and joined with one, and an address nothing answers folds back to the front",
	);
} finally {
	clearTimeout(deadline);
	if (browser) await browser.close().catch(() => {});
	await reapOwned();
}
Deno.exit(0);
