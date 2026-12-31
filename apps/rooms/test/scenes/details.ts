// The conversation card, and the rest of a long refusal.
//
// The title is the way into what this tab knows about the room or line on
// screen. `/details` opens the same card. The directory named there opens that
// directory's conversation. Its title opens the directory card. A room's card
// is where you stand in it and where you leave it. The title's close mark
// asks to leave in this same card. A long error stays two lines
// where it appeared, where More shows the rest and its words can be copied. Both cards are native
// dialogs, so Escape and a press on the dim around them put the reader back on
// the control that opened them.

import type { Page } from "playwright";
import { fail } from "../support/fail.ts";
import { openDirectoryCard } from "./harness.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import { factDirectoryAddress, factPublicRoom, leaveDeletesRoom } from "../../lib/text/conversation_card.ts";
import { reachPublicRoom } from "../../lib/text/conversation.ts";
import { copyError } from "../../lib/text/controls.ts";
import { phaseConnected } from "../../lib/text/directory.ts";
import { roomManagerDiscardSay, roomManagerHeldHint, roomModeratorHeldHint } from "../../lib/text/room_authority.ts";

export async function run(tab: Page): Promise<void> {
	// ── A long refusal stays in its slot ─────────────────────────────────
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#helpBtn");
	await tab.waitForSelector("#helpTitle");
	// The writing help is drawn by the real parser, so it is either there whole
	// or the parser failed in the one place a reader is told what it does.
	await tab.click("#helpWritingTab");
	await tab.waitForSelector("#helpWritingPanel .help-example").catch(() =>
		fail("Help did not show how to write a message")
	);
	await tab.click("#helpGlossaryTab");
	await tab.click("#glossarySecret");
	await tab.waitForSelector("#kitchenSink").catch(() =>
		fail("Help did not open the parts catalog for the long refusal")
	);
	const boxed = await tab.evaluate(() => {
		const why = document.getElementById("kitchenLongSaid");
		const sample = why?.closest(".kitchen-sample");
		if (!(why instanceof HTMLElement) || sample == null) return null;
		const a = why.getBoundingClientRect();
		const b = sample.getBoundingClientRect();
		return {
			overflows: Math.round(a.right) > Math.round(b.right + 1) ||
				Math.round(a.bottom) > Math.round(b.bottom + 1),
			show: why.querySelector(".clamp-more") != null,
			// The word stands where the cut is, at the end of the last line shown.
			below: (why.querySelector(".clamp")?.getBoundingClientRect().bottom ?? 0) -
				(why.querySelector(".clamp-more")?.getBoundingClientRect().bottom ?? 0),
		};
	});
	if (boxed === null) fail("the parts catalog has no long refusal beside a field");
	if (!boxed.show) fail("a long refusal in the catalog is not held with More");
	if (Math.abs(boxed.below) > 6) fail(`More stands ${boxed.below}px off the last line of a held refusal`);
	if (boxed.overflows) fail("a long refusal in the catalog shoved the field's sample off the card");
	await tab.click("#kitchenDynamicRefusalRun");
	await tab.waitForSelector("#kitchenDynamicRefusal .clamp-more").catch(() =>
		fail("a long refusal that arrived after mount was not held with More")
	);
	// The cut form is measured against the whole one, so a change of type
	// between them would cut the text in one and not the other, and never settle.
	const types = await tab.evaluate(() => {
		const said = document.getElementById("kitchenDynamicRefusal");
		const cut = said?.querySelector(".clamp-held > .clamp");
		if (!(said instanceof HTMLElement) || !(cut instanceof HTMLElement)) return null;
		const whole = document.createElement("p");
		whole.className = "said";
		whole.dataset.kind = said.dataset.kind;
		said.after(whole);
		const type = (element: HTMLElement) => {
			const style = getComputedStyle(element);
			return [style.fontSize, style.fontWeight, style.lineHeight, style.overflowWrap, style.color].join(" ");
		};
		const found = { cut: type(cut), whole: type(whole) };
		whole.remove();
		return found;
	});
	if (types === null) fail("the refusal that arrived after mount is gone");
	if (types.cut !== types.whole) {
		fail(`a long refusal is set as ${types.cut} once cut, and as ${types.whole} whole`);
	}
	await tab.click("#kitchenLongSaid .clamp-more");
	await tab.waitForSelector('#kitchenLongSaid .clamp-more[aria-expanded="true"]')
		.catch(() => fail("More did not show the rest of the refusal where it stands"));
	const rest = await tab.evaluate(() => {
		const why = document.getElementById("kitchenLongSaid");
		const text = why?.querySelector(".clamp");
		const sample = why?.closest(".kitchen-sample");
		if (!(text instanceof HTMLElement) || sample == null) return null;
		return {
			text: text.textContent ?? "",
			overflows:
				Math.round(text.getBoundingClientRect().right) > Math.round(sample.getBoundingClientRect().right + 1),
		};
	});
	if (rest === null) fail("the refusal shown whole is gone");
	if (!rest.text.includes("unreachableswissnum")) {
		fail("the refusal shown whole did not carry the locator it named");
	}
	if (rest.overflows) fail("the refusal shown whole ran out of its sample");
	// An error's words leave the page two ways: selected by hand, or by its copy control.
	const words = tab.locator("#kitchenLongSaid .clamp");
	const box = await words.boundingBox();
	if (box === null) fail("the refusal shown whole has no box");
	await tab.mouse.move(box.x + 2, box.y + 6);
	await tab.mouse.down();
	await tab.mouse.move(box.x + box.width * 0.6, box.y + 6, { steps: 4 });
	await tab.mouse.up();
	const selected = await tab.evaluate(() => getSelection()?.toString() ?? "");
	if (selected.length < 5 || !rest.text.startsWith(selected.trim())) {
		fail(`dragging over a refusal selected ${JSON.stringify(selected)}`);
	}
	await tab.evaluate(() => {
		document.addEventListener("copy", () => {
			const field = document.activeElement;
			document.body.dataset.copied = field instanceof HTMLTextAreaElement ? field.value : "";
		}, { once: true });
	});
	await tab.locator("#kitchenLongSaid").getByRole("button", { name: copyError }).click();
	const copied = await tab.evaluate(() => document.body.dataset.copied);
	if (copied !== rest.text) fail(`copying a refusal took ${JSON.stringify(copied)}`);
	await tab.locator("#kitchenLongSaid .clamp-more").focus();
	// Shown whole, the text marks itself as scrolling and draws its fading edge
	// only where it scrolls inside its bound. The bound is set to one line, then
	// to more than the text needs, and the element is read once it has settled.
	const edge = (scrolls: boolean) =>
		tab.waitForFunction(
			(scrolls) => {
				const text = document.querySelector("#kitchenLongSaid .clamp[data-whole]");
				if (!(text instanceof HTMLElement)) return false;
				const masked = getComputedStyle(text).maskImage !== "none";
				return text.hasAttribute("data-scrolls") === scrolls && masked === scrolls &&
					(text.scrollHeight > text.clientHeight + 1) === scrolls;
			},
			scrolls,
			{ timeout: 10_000 },
		);
	const bound = (lines: number | null) =>
		tab.locator("#kitchenLongSaid .clamp[data-whole]").evaluate(
			(text, lines) =>
				lines === null
					? text.style.removeProperty("max-height")
					: text.style.setProperty("max-height", `calc(${lines} * 1lh)`),
			lines,
		);
	await bound(1);
	await edge(true).catch(() => fail("a refusal that scrolls in its bound has no mark or no fading edge"));
	await bound(1000);
	await edge(false).catch(() => fail("a refusal that fits its bound kept its mark or its fading edge"));
	await bound(null);
	await tab.keyboard.press("Enter");
	await tab.waitForSelector('#kitchenLongSaid .clamp-more[aria-expanded="false"]')
		.catch(() => fail("Less did not hold the refusal to its lines again"));
	if (await tab.evaluate(() => document.activeElement?.closest("#kitchenLongSaid") == null)) {
		fail("holding the refusal again moved focus away from it");
	}
	if (await tab.locator("#kitchenSink").count() === 0) {
		fail("reading the rest of a refusal threw the catalog away");
	}
	await tab.click("#kitchenBack");
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#settingsTitle");
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#settingsTitle", { state: "hidden" });

	// ── The title is the way into this conversation ──────────────────────
	await tab.click("#roomAbout");
	await tab.waitForSelector("#convcardTitle").catch(() => fail("the room title did not open what is known about it"));
	const about = await tab.evaluate(() => ({
		title: document.getElementById("convcardTitle")?.textContent?.trim() ?? "",
		shared: document.getElementById("convcardShared")?.textContent?.trim() ?? "",
		facts: document.querySelector("#convcardTitle")?.closest(".modal-card")?.querySelector(".dirfacts")
			?.textContent ?? "",
		pressed: document.getElementById("roomAbout")?.getAttribute("aria-expanded"),
	}));
	if (!about.title.includes("lobby")) {
		fail(`the conversation card is titled ${JSON.stringify(about.title)}`);
	}
	if (about.shared === "" || about.shared === "…") {
		fail("the conversation card did not offer a locator to copy");
	}
	if (about.shared.includes("/s/")) {
		fail("a public room joined by name offered a sturdyref instead of the directory locator");
	}
	const kind = (await tab.textContent("#convcardUriKind"))?.trim() ?? "";
	if (kind !== factDirectoryAddress) {
		fail(`the conversation card labeled the locator ${JSON.stringify(kind)}`);
	}
	// Compare with the text catalog so the proof shares the application
	// wording while checking that the conversation explains its reachability.
	const reach = ((await tab.textContent("#convcardReach")) ?? "").replace(/\s+/g, " ").trim();
	if (reach !== reachPublicRoom("#lobby")) {
		fail(`the conversation card did not say why the locator is the directory's: ${JSON.stringify(reach)}`);
	}
	if (!about.facts.includes(factPublicRoom) || !about.facts.includes(phaseConnected)) {
		fail(`the conversation card did not say what this room is: ${JSON.stringify(about.facts)}`);
	}
	if ((await tab.getAttribute("#convcardAboutTab", "aria-selected")) !== "true") {
		fail("the room card did not open on About");
	}
	if (await tab.locator("#convcardModerationTab").count() !== 0) {
		fail("the room card offered moderation without its capability");
	}
	await tab.click("#convcardCapabilitiesTab");
	await tab.fill("#convcardStewardTake", "ocapn://draft.example/s/draft");
	await tab.click("#convcardAboutTab");
	await tab.click("#convcardCapabilitiesTab");
	if (await tab.inputValue("#convcardStewardTake") !== "ocapn://draft.example/s/draft") {
		fail("switching room-detail tabs discarded an unsaved capability draft");
	}
	await tab.click("#convcardClose");
	await tab.waitForSelector("#settingsUnsavedTitle").catch(() =>
		fail("closing room details with a capability draft did not stack the discard question")
	);
	await tab.click("#settingsUnsavedKeep");
	await tab.waitForSelector("#settingsUnsavedTitle", { state: "detached" });
	if (await tab.inputValue("#convcardStewardTake") !== "ocapn://draft.example/s/draft") {
		fail("keeping a room capability draft did not return to the intact form");
	}
	await tab.fill("#convcardStewardTake", "");
	const capGroup = (await tab.locator('[aria-label="Room links"]').textContent()) ?? "";
	if (!capGroup.includes("Available through the held room manager")) {
		fail(`the conversation card did not show its moderation capability: ${JSON.stringify(capGroup)}`);
	}
	const manager = (await tab.textContent("#convcardManager"))?.trim() ?? "";
	if (!manager.startsWith("ocapn://") || !manager.includes("/s/")) {
		fail(`the conversation card did not expose its passable room manager: ${JSON.stringify(manager)}`);
	}
	if (!capGroup.replace(/\s+/g, " ").includes(roomManagerHeldHint)) {
		fail(`the room manager did not explain the bounds and consequence of sharing it: ${JSON.stringify(capGroup)}`);
	}
	if (await tab.locator("#convcardStewardClaim").count() !== 1) {
		fail("the held room manager did not offer moderator capability issuance");
	}
	if (await tab.locator("#convcardStewardTake").count() !== 1) {
		fail("the conversation card did not offer a place to take a shared moderator capability");
	}
	await tab.click("#convcardStewardClaim");
	await tab.waitForFunction(() =>
		document.querySelector('[aria-label="Room links"]')?.textContent?.includes("Held by this session") ===
			true
	).catch(async () => {
		const state = await tab.evaluate(() => ({
			refusal: document.getElementById("convcardStewardSaid")?.textContent,
			claim: document.getElementById("convcardStewardClaim")?.textContent,
			retained: document.getElementById("convcardSteward") != null,
			authority: document.querySelector('[aria-labelledby="convcardRoomAuthorityTitle"] dl')?.textContent,
		}));
		fail(`claiming moderation did not make possession visible in the room details: ${JSON.stringify(state)}`);
	});
	await tab.waitForSelector("#convcardSteward").catch(() =>
		fail("claiming moderation did not expose its handover capability in the room details")
	);
	if (await tab.locator("#convcardStewardClaim").count() !== 0) {
		fail("issuing moderation left the manager-backed action available a second time");
	}
	const steward = (await tab.textContent("#convcardSteward"))?.trim() ?? "";
	if (!steward.startsWith("ocapn://") || !steward.includes("/s/")) {
		fail(`the conversation card exposed an invalid moderator capability: ${JSON.stringify(steward)}`);
	}
	const stewardHint = (await tab.textContent("#convcardStewardHint"))?.trim() ?? "";
	if (stewardHint !== roomModeratorHeldHint) {
		fail(`the moderator capability did not explain the authority being copied: ${JSON.stringify(stewardHint)}`);
	}
	await tab.waitForSelector("#convcardModerationTab").catch(() =>
		fail("holding moderation authority did not reveal the room's moderation operations")
	);
	await tab.click("#convcardModerationTab");
	if (await tab.locator('[aria-label="Room moderation"]').count() !== 1) {
		fail("the Moderation tab did not contain the room-scoped operations");
	}
	await tab.click("#convcardCapabilitiesTab");
	const linkBeforeDrop = (await tab.textContent("#convcardRoomLink"))?.trim() ?? "";
	await tab.click("#convcardStewardDropAsk");
	const dropQuestion = tab.getByRole("group", { name: "Discard room moderator link" });
	if (!(await dropQuestion.textContent())?.includes("Other copies still work")) {
		fail("discarding moderation did not distinguish local release from revocation");
	}
	await dropQuestion.getByRole("button", { name: "Discard link" }).click();
	await tab.waitForSelector("#convcardSteward", { state: "detached" });
	if ((await tab.textContent("#convcardRoomLink"))?.trim() !== linkBeforeDrop) {
		fail("discarding moderation also discarded the room link");
	}
	if (await tab.locator("#convcardModerationTab").count() !== 0) {
		fail("discarding moderation left live moderation operations visible");
	}
	await tab.fill("#convcardStewardTake", steward);
	await tab.getByRole("button", { name: "Take link" }).click();
	await tab.waitForFunction(() =>
		document.querySelector('[aria-label="Room links"]')?.textContent?.includes("Held by this session") ===
			true
	).catch(() => fail("a moderator capability discarded locally could not be taken again"));
	await tab.waitForSelector("#convcardModerationTab");
	await tab.click("#convcardManagerDropAsk");
	const discardManager = tab.getByRole("group", { name: "Discard room manager link" });
	if (!(await discardManager.textContent())?.includes(roomManagerDiscardSay)) {
		fail("discarding room management did not distinguish local custody from revocation");
	}
	await discardManager.getByRole("button", { name: "Discard link" }).click();
	await tab.waitForSelector("#convcardManager", { state: "detached" });
	if ((await tab.textContent("#convcardRoomLink"))?.trim() !== linkBeforeDrop) {
		fail("discarding room management changed the room link");
	}
	if ((await tab.textContent("#convcardSteward"))?.trim() !== steward) {
		fail("discarding room management changed the retained moderator capability");
	}
	await tab.fill("#convcardManagerTake", manager);
	await tab.getByRole("button", { name: "Take manager link" }).click();
	await tab.waitForSelector("#convcardManager").catch(() =>
		fail("a discarded room manager capability could not be taken again")
	);
	if (about.pressed !== "true") fail("the title did not say the card was open");
	const hash = await tab.evaluate(() => document.querySelector("#convcardTitle .hash")?.textContent ?? "");
	if (hash !== "#") fail("a public room's card did not wear the hash the rest of the page wears");
	await tab.click("#convcardAboutTab");
	await tab.waitForSelector("#convcardStanding").catch(() =>
		fail("the conversation card did not offer where you are in this room")
	);
	await tab.click("#convcardLeaveAsk");
	await tab.waitForSelector("#convcardLeaveSaid").catch(() => fail("Leave this room did not ask before leaving"));
	const leaving = (await tab.textContent("#convcardLeaveSaid")) ?? "";
	if (!leaving.includes(leaveDeletesRoom)) {
		fail(`leaving a room this tab is alone in did not say it deletes the room: ${JSON.stringify(leaving)}`);
	}
	await tab.click("#convcardLeaveStay");
	await tab.waitForSelector("#convcardLeaveAsk").catch(() => fail("Stay did not put Leave this room back"));
	await tab.keyboard.press("Escape");
	await tab.waitForFunction(() => document.getElementById("convcardTitle") === null)
		.catch(() => fail("Escape did not put the conversation away after staying"));
	await tab.click("#leaveBtn");
	await tab.waitForSelector("#convcardLeaveSaid").catch(() =>
		fail("the title's mark did not ask before leaving the room")
	);
	await tab.click("#convcardLeaveStay");
	await tab.waitForSelector("#convcardLeaveAsk").catch(() =>
		fail("Stay from the title's mark did not keep the room")
	);
	await tab.click("#convcardDir");
	await tab.waitForFunction(() => location.pathname === "/directory", { timeout: 10_000 }).catch(() =>
		fail("the directory named on the conversation card did not open that directory")
	);
	await openDirectoryCard(tab);
	const dirTitle = (await tab.textContent("#dircardTitle"))?.toLowerCase() ?? "";
	if (!dirTitle.includes("directory")) {
		fail(`the directory card is titled ${JSON.stringify(dirTitle)}`);
	}
	await tab.keyboard.press("Escape");
	await tab.waitForFunction(() => document.getElementById("dircardTitle") === null)
		.catch(() => fail("Escape did not put the directory conversation back"));
	await tab.waitForFunction(() => document.activeElement?.id === "roomAbout")
		.catch(() => fail("closing the directory card did not return focus to the title"));
	await namedRoomRow(tab, "lobby").locator(".room-open").click();
	await tab.waitForSelector("[data-sendable] #line");

	await tab.click("#roomAbout");
	await tab.waitForSelector("#convcardTitle").catch(() => fail("returning to the room did not restore its title"));
	await tab.keyboard.press("Escape");
	await tab.waitForFunction(() => document.getElementById("convcardTitle") === null)
		.catch(() => fail("Escape did not put the conversation away"));
	await tab.waitForFunction(() => document.activeElement?.id === "roomAbout")
		.catch(() => fail("closing the conversation card did not return focus to the title"));

	await tab.fill("#line", "/details");
	await tab.press("#line", "Enter");
	await tab.waitForSelector("#convcardTitle").catch(() =>
		fail("/details did not open what is known about this room")
	);
	const again = await tab.evaluate(() => document.getElementById("convcardTitle")?.textContent?.trim() ?? "");
	if (!again.includes("lobby")) fail(`/details opened a card titled ${JSON.stringify(again)}`);
	await tab.keyboard.press("Escape");
	await tab.waitForFunction(() => document.getElementById("convcardTitle") === null)
		.catch(() => fail("Escape did not close the card /details opened"));
	await tab.waitForFunction(() => document.activeElement?.id === "line")
		.catch(() => fail("closing the card /details opened did not return focus to the composer"));
}
