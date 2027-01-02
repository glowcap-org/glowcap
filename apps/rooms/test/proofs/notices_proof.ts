// The shipped notice components in a real browser, where their effects and
// timers run. A refusal whose control has gone is raised as a notice, one still
// on screen is not, and a notice keeps its time while its tab is hidden.
import { Buffer } from "node:buffer";
import { type Browser, chromium } from "playwright";
import type { NoticesPage } from "../scenes/notices_fixture.tsx";
import type { LateControl } from "../scenes/late_controls.tsx";
import { coveredRefusals, putAwayRefusals, severalChanges } from "../scenes/covered_refusals.ts";
import { keptForms } from "../scenes/kept_forms.ts";
import { leftSaves } from "../scenes/left_saves.ts";
import { noticeTiming, timePasses } from "../scenes/notice_timing.ts";
import { phoneJoins } from "../scenes/phone_joins.ts";
import { dismissJoinRefusal, retryCountdown, retryJoin } from "../../lib/text/admission.ts";
import {
	accessChangeRefused,
	closeDmRefused,
	invitationDeclineRefused,
	invitationTakeRefused,
	kickRefused,
	leaveRefused,
	messageRetry,
	messageSendAgain,
	operationsLinksRefused,
	pressRefused,
	roomAccessRefused,
	standingAway,
	standingRefused,
} from "../../lib/text/controls.ts";
import {
	archiveChoosePeer,
	archiveHistoryTitle,
	archiveShareWith,
	historyShareRefused,
} from "../../lib/text/conversation_card.ts";
import {
	historyKeepLabel,
	historySwitchBackRefused,
	sessionDataClearLocalCommit,
} from "../../lib/text/session_settings.ts";
import { accessText } from "../../lib/text/access.ts";
import { operatorLinkRemove, operatorRevokeAsk } from "../../lib/text/operator.ts";
import { publishRefused } from "../../lib/text/peering.ts";
import { archiveDoorOpen } from "../../lib/text/archive.ts";
import {
	messageDiscard,
	messageMayRepeat,
	messageNotSent,
	rowDeclineInvitation,
	rowLeave,
	rowTakeInvitation,
	standingWhyLabel,
} from "../../lib/text/conversation.ts";
import { memberProfileText, profileRefused } from "../../lib/text/member_card.ts";
import { moderationKick, moderationKickAsk } from "../../lib/text/room_authority.ts";
import { scenarioDeadline } from "../support/deadline.ts";
import { lateDeployment } from "../scenes/late_deployment.ts";
import { cardGrowth } from "../scenes/card_growth.ts";
import { drawnCards } from "../scenes/record_end.ts";
import { openingDirect } from "../scenes/opening_direct.ts";
import { operatorChoosing } from "../scenes/operator_choice.ts";
import { refusedReads } from "../scenes/refused_reads.ts";
import { fail } from "../support/fail.ts";
import { ROOT } from "../support/paths.ts";

declare const notices: NoticesPage;

const deadline = scenarioDeadline("notices");
const out = await Deno.makeTempDir({ prefix: "rooms-notices-" });
let browser: Browser | null = null;
let front: Deno.HttpServer | null = null;
try {
	const built = await new Deno.Command(Deno.execPath(), {
		args: [
			"bundle",
			`--config=${ROOT}apps/rooms/deno.json`,
			"--platform=browser",
			`--outdir=${out}`,
			`${ROOT}apps/rooms/test/scenes/notices_fixture.tsx`,
			`${ROOT}apps/rooms/test/scenes/phone_join_fixture.tsx`,
		],
		stdout: "piped",
		stderr: "piped",
	}).output();
	if (!built.success) fail(new TextDecoder().decode(built.stderr));
	const [script, phoneScript, tokens] = await Promise.all([
		Deno.readFile(`${out}/notices_fixture.js`),
		Deno.readFile(`${out}/phone_join_fixture.js`),
		Deno.readFile(`${ROOT}ui/tokens.css`),
	]);
	front = Deno.serve(
		{ port: 0, hostname: "127.0.0.1", onListen() {} },
		async (request) => {
			const { pathname } = new URL(request.url);
			if (pathname === "/page.js" || pathname === "/phone.js") {
				return new Response(pathname === "/page.js" ? script : phoneScript, {
					headers: { "content-type": "text/javascript" },
				});
			}
			if (pathname === "/rooms.wasm") {
				const artifact = await Deno.open(`${ROOT}zig-out/wasm/rooms/rooms_browser_bg.wasm`);
				return new Response(artifact.readable, { headers: { "content-type": "application/wasm" } });
			}
			if (pathname === "/tokens.css") {
				return new Response(tokens, { headers: { "content-type": "text/css" } });
			}
			if (/^\/[a-z-]+\.css$/.test(pathname)) {
				const sheet = await Deno.open(`${ROOT}apps/rooms/web/ui/styles${pathname}`);
				return new Response(sheet.readable, { headers: { "content-type": "text/css" } });
			}
			// What a card's size and place are proved on wears the page's own styles.
			const styles = pathname === "/drawn" ? '<link rel="stylesheet" href="/page.css">' : "";
			const src = pathname === "/phone" ? "/phone.js" : "/page.js";
			return new Response(
				`<!doctype html><link rel="stylesheet" href="/tokens.css">${styles}<div id="app"></div><script type="module" src="${src}"></script>`,
				{
					headers: { "content-type": "text/html" },
				},
			);
		},
	);
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const page = await browser.newPage();
	page.setDefaultTimeout(10_000);
	const errors: string[] = [];
	page.on("pageerror", (error) => errors.push(String(error)));
	await page.clock.install();
	await page.goto(`http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/`);
	await page.waitForSelector("#act").catch((error) => fail(`the page did not draw: ${errors.join("; ") || error}`));
	const show = (patch: Parameters<NoticesPage["show"]>[0]) => {
		deadline.at(`showing ${JSON.stringify(patch)}`);
		return page.evaluate((patch) => notices.show(patch), patch);
	};
	const refuseActs = () => page.evaluate(() => notices.refuseActs("the route broke"));
	const texts = () => page.locator(".toast-text").allInnerTexts();
	const raised = (text: string) =>
		page.locator(".toast-text", { hasText: text }).waitFor().catch(async () =>
			fail(`no notice says ${JSON.stringify(text)}, only ${JSON.stringify(await texts())}; ${errors.join("; ")}`)
		);

	await page.evaluate(() => notices.answer("while shown"));
	await page.click("#act");
	await page.evaluate(() => notices.settle("while shown"));
	await page.waitForFunction(() => document.querySelector("#act") != null);
	await show({ surface: "closed" });
	await page.evaluate(() => notices.answer("once closed"));
	await raised("Late answer: once closed");
	await page.click("#act");
	await show({ surface: "gone" });
	// A notice under the pointer stays, so the pointer leaves the corner.
	await page.mouse.move(1200, 700);
	await page.evaluate(() => {
		notices.answer("once gone");
		notices.settle("once gone");
	});
	await raised("Late answer: once gone");
	await raised("Late act:");
	const said = await texts();
	if (said.length !== 3 || said.some((text) => text.includes("while shown"))) {
		fail(`a refusal still on screen was raised as a notice: ${JSON.stringify(said)}`);
	}

	// Each notice leaves by itself, and one behind another tab waits for the return.
	const hide = (hidden: boolean) =>
		page.evaluate((hidden) => {
			Object.defineProperty(document, "hidden", { configurable: true, value: hidden });
			document.dispatchEvent(new Event("visibilitychange"));
		}, hidden);
	const minutePasses = () => timePasses(page, 60_000, 4);
	const gone = async () => {
		await minutePasses();
		await page.waitForFunction(() => document.querySelector(".toast") == null);
	};
	// A touch contact can enter a notice without a matching hover exit.
	await page.locator(".toast-slot").first().dispatchEvent("pointerenter", { pointerType: "touch" });
	await gone();
	// An act whose reason is drawn on another tab says it in a notice too.
	await show({ surface: "closed" });
	await page.click("#act");
	await page.evaluate(() => notices.settle("while closed"));
	await raised("Late act:");
	await show({ surface: "gone" });
	await gone();
	await hide(true);
	await page.evaluate(() => notices.raise("Raised behind another tab."));
	await raised("Raised behind another tab.");
	await minutePasses();
	if ((await texts()).length !== 1) fail("a notice ran out while its tab was hidden");
	await hide(false);
	await gone();
	await page.evaluate(() => notices.raise("Raised before its tab was hidden."));
	await raised("Raised before its tab was hidden.");
	await hide(true);
	await minutePasses();
	if ((await texts()).length !== 1) fail("a notice already up ran out once its tab was hidden");
	await hide(false);
	await gone();

	await noticeTiming(page);

	// The sidebar's own rows: each answer lands after its row has gone.
	const answers = [
		[rowTakeInvitation("bo", "den", ""), invitationTakeRefused],
		[rowDeclineInvitation("bo", "den", ""), invitationDeclineRefused],
	] as const;
	for (const [control, refused] of answers) {
		await show({ rows: true });
		await page.getByRole("button", { name: rowLeave("#lobby", "", false) }).click();
		await page.getByRole("button", { name: control }).click();
		await show({ rows: false });
		await page.mouse.move(1200, 700);
		await page.evaluate(() => notices.refuseRows("the route broke"));
		await raised(refused("den", "the route broke"));
		await raised(leaveRefused("#lobby", "").trim());
		await gone();
	}
	// A sidebar put away keeps its rows, so the notice says what they would.
	await show({ rows: true });
	await page.getByRole("button", { name: rowTakeInvitation("bo", "den", "") }).click();
	await show({ hidden: true });
	await page.evaluate(() => notices.refuseRows("the route broke"));
	await raised(invitationTakeRefused("den", "the route broke"));
	await show({ hidden: false, rows: false });
	await gone();
	// A refused away reason goes once it is edited.
	await show({ acts: true });
	const standing = page.locator(".standing");
	const why = page.getByLabel(standingWhyLabel("#lobby"));
	await page.locator(".standing-said").click();
	await why.fill("lunch");
	await why.press("Enter");
	await page.evaluate(() => notices.refuseActs("too long"));
	await standing.getByText("too long").waitFor();
	await page.locator(".standing-said").click();
	await why.fill("tea");
	await standing.getByText("too long").waitFor({ state: "detached" });
	await show({ acts: false });
	// A direct message's history, answered after its card has gone.
	await show({ acts: true });
	await page.locator("#direct").getByRole("button", { name: archiveDoorOpen }).click();
	await page.click("#convcardShareArchive");
	await show({ acts: false });
	await page.mouse.move(1200, 700);
	await refuseActs();
	await raised(historyShareRefused("cy", "the route broke"));
	await gone();
	// The card moved to another direct message first, which was not asked.
	await show({ directs: true });
	await page.locator("#directCard").getByRole("button", { name: archiveDoorOpen }).click();
	await page.click("#convcardShareArchive");
	await page.locator("#directNext").dispatchEvent("click");
	await page.getByRole("dialog", { name: archiveHistoryTitle }).waitFor({ state: "detached" });
	await refuseActs();
	await raised(historyShareRefused("cy", "the route broke"));
	await show({ directs: false });
	await gone();
	// A room card's own acts, answered after the card has gone.
	await show({ acts: true });
	await page.click("#access");
	await page.locator(".standing-said").click();
	await page.getByText(standingAway, { exact: true }).click();
	await page.getByRole("button", { name: archiveDoorOpen }).first().click();
	await page.getByRole("dialog", { name: archiveHistoryTitle }).waitFor();
	await page.getByLabel(archiveShareWith).fill("bo");
	await page.getByLabel(archiveShareWith).press("Enter");
	await show({ acts: false });
	await page.mouse.move(1200, 700);
	await refuseActs();
	for (
		const refused of [
			roomAccessRefused("lobby", "the route broke"),
			standingRefused("#lobby", "").trim(),
			historyShareRefused("bo", "the route broke"),
		]
	) await raised(refused);
	// The room card's tabs stay drawn while hidden. An act refused on the open
	// one keeps the card to say why, and one refused on a hidden tab is a notice
	// that stops neither closing nor leaving.
	await gone();
	for (const next of ["stay", "close", "leave"] as const) {
		await show({ card: true });
		await page.waitForSelector("#card").catch(() => fail(`the room card did not draw: ${errors.join("; ")}`));
		await page.click("#convcardCreateRoomLink");
		if (next !== "stay") await page.click("#convcardAboutTab");
		if (next === "leave") {
			await page.click("#convcardLeaveAsk");
			await page.click("#convcardLeave");
		} else await page.click("#cardClose");
		await refuseActs();
		if (next === "stay") {
			await page.locator("#card").getByText("the route broke").waitFor();
			if ((await texts()).length > 0) fail("a refusal shown on the open tab was also a notice");
		} else await raised(roomAccessRefused("atrium", "the route broke"));
		if (next === "close") await page.waitForSelector("#cardClosed");
		if (next === "leave") await page.waitForFunction(() => notices.left === 1);
		await show({ card: false });
		await gone();
	}
	// A confirmed leave shows that it waits. Closing the card meanwhile does not
	// drop it, and staying does.
	for (const next of ["close", "stay"] as const) {
		await show({ card: true });
		await page.click("#convcardCreateRoomLink");
		await page.click("#convcardAboutTab");
		await page.click("#convcardLeaveAsk");
		await page.click("#convcardLeave");
		await page.waitForSelector("#convcardLeave[data-busy]");
		await page.click(next === "close" ? "#cardClose" : "#convcardLeaveStay");
		await refuseActs();
		await raised(roomAccessRefused("atrium", "the route broke"));
		if (next === "close") await page.waitForFunction(() => notices.left === 2);
		await gone();
		if (await page.evaluate(() => notices.left) !== 2) fail(`${next} after a confirmed leave`);
		await show({ card: false });
	}
	// The way to Settings inside the card waits for the card's own act too.
	await show({ card: true });
	await page.click("#convcardCreateRoomLink");
	await page.click("#convcardAboutTab");
	await page.locator("#card").getByRole("button", { name: archiveDoorOpen }).click();
	await page.getByRole("button", { name: archiveChoosePeer }).click();
	if (await page.evaluate(() => notices.settingsTab()) != null) fail("Settings opened over a card still at work");
	await refuseActs();
	await page.waitForFunction(() => notices.settingsTab() != null);
	const tab = await page.evaluate(() => notices.settingsTab());
	if (tab !== "session") fail(`the way to an archive peer opened Settings on ${tab}`);
	// The card goes with a dialog still open on it, and its notice stays.
	await show({ card: false });
	const stayed = await texts();
	if (stayed.join() !== roomAccessRefused("atrium", "the route broke")) {
		fail(`a card that went with its dialog left the notices ${JSON.stringify(stayed)}`);
	}
	await page.mouse.move(1200, 700);
	await gone();
	// An operator's card that closes over its act leaves the refusal to a notice.
	await show({ late: "operator" });
	await page.click(`#late button:text-is("${operatorRevokeAsk}")`);
	await page.click(`#late button:text-is("${operatorLinkRemove}")`);
	await page.click("#putAway");
	await page.mouse.move(1200, 700);
	await refuseActs();
	await raised(pressRefused(operatorLinkRemove, "", "plans").trim());
	await show({ late: null });
	await gone();
	await lateDeployment(page, show, gone);
	await openingDirect(page, show);
	await cardGrowth(page, show);
	await drawnCards(browser, `http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/drawn`);
	// An answered question is over, so another can be answered while the act the
	// first one held back is still running.
	await show({ late: "question" });
	for (const again of [false, true]) {
		if (again) await page.click("#questionType");
		await page.click("#questionAct");
		await page.click("#settingsUnsavedDiscard", { timeout: 3000 })
			.catch((error) => fail(`${again ? "a second" : "the"} question could not be answered: ${error}`));
		await page.locator("#settingsUnsavedDiscard").waitFor({ state: "hidden", timeout: 3000 })
			.catch((error) => fail(`an answered question stayed up: ${error}`));
	}
	await show({ late: null });
	await refusedReads(page, show);
	await operatorChoosing(page, show);
	// A bridge identity being filled in outlives the seat it was opened for. Its
	// password does not, and no act leaves one behind.
	await show({ seated: true });
	const nick = page.getByLabel("Nick", { exact: true });
	const password = page.locator("#seated input[type=password]");
	const typed = async (when: string, held: string) => {
		const at = [await nick.inputValue(), await password.inputValue()];
		if (at.join() !== `typed-nick,${held}`) fail(`${when} the bridge form held ${JSON.stringify(at)}`);
	};
	await nick.fill("typed-nick").catch(() => fail(`the bridge form did not draw: ${errors.join("; ")}`));
	await password.fill("secret");
	await page.click("#seatEnd");
	await typed("once the seat ended,", "");
	await page.click("#seatNext");
	await password.and(page.locator(":enabled")).waitFor();
	await typed("in the next seat,", "");
	await password.fill("secret");
	await page.click("#convcardBridgeAct-cancel");
	await typed("after another act,", "");
	await refuseActs();
	await show({ seated: false });
	await gone();
	await keptForms(page, show);
	await gone();
	await leftSaves(page, show, gone);
	await gone();
	await coveredRefusals(page, show, gone);
	await putAwayRefusals(page, show, gone);
	await severalChanges(page, show);
	// A member's own row says why they were not removed. Once the row goes, a
	// notice does, and a member who comes back brings no old refusal.
	for (const left of ["nothing", "row", "list"] as const) {
		await show({ moderation: "listed" });
		const cy = page.locator("#moderation .entry", { hasText: "cy" });
		await cy.getByRole("button", { name: moderationKickAsk }).click();
		await cy.getByRole("button", { name: moderationKick, exact: true }).click();
		if (left !== "nothing") {
			await show({ moderation: left === "row" ? "gone" : null });
			await cy.waitFor({ state: "detached" });
		}
		await refuseActs();
		if (left === "nothing") {
			await cy.getByText("the route broke").waitFor();
			if ((await texts()).length > 0) fail("a refusal on a member's row was also a notice");
		} else await raised(kickRefused("cy", "lobby", "the route broke"));
		await show({ moderation: "listed" });
		await cy.waitFor();
		if (left !== "nothing" && await cy.getByText("the route broke").count() > 0) {
			fail("a member who came back still shows the old refusal");
		}
		await show({ moderation: null });
		await gone();
	}
	// The session takes one kick in a room at a time, so a second waits.
	await show({ moderation: "listed" });
	const kick = (name: string) =>
		page.locator("#moderation .entry", { hasText: name }).getByRole("button", {
			name: moderationKick,
			exact: true,
		});
	for (const name of ["bo", "cy"]) {
		await page.locator("#moderation .entry", { hasText: name }).getByRole("button", { name: moderationKickAsk })
			.click();
	}
	await kick("bo").click();
	if (!await kick("cy").isDisabled()) fail("a second member could be asked to leave while the first was");
	await refuseActs();
	await page.locator("#moderation").getByText("the route broke").waitFor();
	if (await kick("cy").isDisabled()) fail("a kick that ended still held the other");
	await show({ moderation: null });
	// The operations links do the same for their Settings tab.
	for (const left of [false, true]) {
		await show({ links: true });
		await page.waitForSelector("#links").catch(() => fail(`the links did not draw: ${errors.join("; ")}`));
		await page.click("#linksSave");
		if (left) await page.click("#linksLeave");
		await page.click("#linksClose");
		await refuseActs();
		if (left) {
			await raised(operationsLinksRefused("").trim());
			await page.waitForSelector("#linksClosed");
		} else {
			await page.locator("#links").getByText("the route broke").waitFor();
			if ((await texts()).length > 0) fail("a refusal the links show was also a notice");
		}
		await show({ links: false });
		await gone();
	}
	// Each of these is pressed, taken away, and refused.
	const access = accessChangeRefused(accessText.revokedName, "");
	const late: Record<
		Exclude<
			LateControl,
			| "room"
			| "accessName"
			| "deployment"
			| "suspended"
			| "recovery"
			| "recoverySeveral"
			| "search"
			| "bridgeRead"
			| "sweep"
			| "question"
			| "choice"
		>,
		readonly [presses: readonly string[], said: string]
	> = {
		operator: [
			[`#late button:text-is("${operatorRevokeAsk}")`, `#late button:text-is("${operatorLinkRemove}")`],
			pressRefused(operatorLinkRemove, "", "plans"),
		],
		history: [["#keepHistoryToggle", "#historyErase"], pressRefused(historyKeepLabel, "")],
		archive: [["#sessionArchiveUse"], historySwitchBackRefused("")],
		sessionData: [["#stateClearAsk", "#stateClear"], pressRefused(sessionDataClearLocalCommit, "")],
		directory: [["#dircardLeaveAsk", "#dircardLeave"], leaveRefused("directory", "")],
		direct: [[".dms .room-leave"], closeDmRefused("cy", "")],
		profile: [
			[`text="${memberProfileText.add}"`, `text="${memberProfileText.save}"`],
			profileRefused("lobby", ""),
		],
		bridge: [[`text="Link to IRC"`], pressRefused("Link to IRC", "")],
		peering: [["#peeringPublish"], publishRefused("library", "")],
		accessRow: [[`dialog button:text-is("${accessText.remove}")`], access],
		accessCard: [[`dialog button:text-is("${accessText.remove}")`], access],
		share: [
			[`text="${accessText.giveUpControl}"`],
			accessChangeRefused(accessText.held, ""),
		],
		shareLink: [
			[`text="${accessText.prepareControl}"`],
			accessChangeRefused(accessText.held, ""),
		],
	};
	// An access renamed on another device shows its new name, and a name being
	// typed stays.
	for (const typed of [null, "mine"]) {
		await show({ late: "accessName" });
		const name = page.locator("#sessionGrantLabel");
		await name.waitFor().catch((error) => fail(`${errors.join("; ") || error}`));
		if (typed != null) await name.fill(typed);
		await page.locator("#rename").dispatchEvent("click");
		const now = await name.inputValue();
		if (now !== (typed ?? "desk")) fail(`an access renamed elsewhere shows ${JSON.stringify(now)}`);
		await show({ late: null });
	}
	// Closing the card on an import under way waits for it. One that went
	// through closes the card, and one refused keeps it to say why.
	for (const lands of [true, false]) {
		await show({ late: "sessionData" });
		await page.setInputFiles("#stateImport", {
			name: "state.json",
			mimeType: "application/json",
			buffer: Buffer.from("{}"),
		});
		await page.click("#stateImportGo");
		await page.locator("#stateImportGo[data-busy]").waitFor();
		await page.keyboard.press("Escape");
		if (lands) {
			await page.evaluate(() => notices.landActs());
			await page.locator("#stateImport").waitFor({ state: "detached" })
				.catch(() => fail("an import that went through left its card asking"));
		} else {
			await refuseActs();
			await page.locator("dialog").getByText("the route broke").waitFor();
			if (await page.locator("#settingsUnsavedKeep").count() > 0) {
				fail("a refused import asked to discard its file over the reason");
			}
			if ((await texts()).length > 0) fail("an import refused on its card was also a notice");
		}
		await show({ late: null });
	}
	for (const [control, [presses, refused]] of Object.entries(late)) {
		await show({ late: control as LateControl });
		for (const press of presses) {
			await page.click(press).catch((error) => fail(`${control}: ${errors.join("; ") || error}`));
		}
		await show({ late: null });
		await page.mouse.move(1200, 700);
		await refuseActs();
		await raised(refused.trim());
		await gone();
	}
	// A card fading out says nothing, so a refusal then is a notice at once. The
	// page's clock stands still, which holds the card where it is.
	const fading = [
		["directory", late.directory[0], "#dircardClose", late.directory[1]],
		["room", ["#convcardRoomPolicy"], "#convcardClose", roomAccessRefused("atrium", "")],
	] as const;
	for (const [card, presses, close, refused] of fading) {
		await show({ late: card });
		for (const press of [...presses, close]) await page.click(press);
		await refuseActs();
		await raised(refused.trim());
		if (await page.locator(close).count() === 0) fail(`the ${card} card had gone before it was refused`);
		await show({ late: null });
		await page.mouse.move(1200, 700);
		await gone();
	}
	// A notice opened in full goes, and closing it leaves the keyboard where it was.
	await show({ surface: "shown" });
	await page.focus("#act");
	await page.evaluate(() => notices.raise("A long reason. ".repeat(40)));
	await page.locator(".toast-more").focus();
	await page.keyboard.press("Enter");
	await page.locator("dialog[open]").waitFor();
	await page.keyboard.press("Escape");
	await page.locator("dialog[open]").waitFor({ state: "detached" });
	const back = await page.evaluate(() => document.activeElement?.id);
	if (back !== "act") fail(`closing a notice's detail left the keyboard on ${JSON.stringify(back)}`);
	await show({ surface: "gone" });
	// A wait is counted from its own start, however long its place has been up.
	const first = await page.evaluate(() =>
		new Promise<string>((drawn) => {
			const place = document.querySelector("#wait")!;
			new MutationObserver((_, seen) => {
				seen.disconnect();
				drawn(place.querySelector(".retry-countdown")?.textContent ?? "");
			}).observe(place, { childList: true, subtree: true });
			notices.wait(5);
		})
	);
	if (first !== retryCountdown(5)) fail(`a new wait of five seconds first said ${JSON.stringify(first)}`);
	// A line that holds what it was to send offers it again, or lets it go.
	for (const [state, label] of [["failed", messageRetry], ["unconfirmed", messageSendAgain]] as const) {
		await show({ unsent: state });
		const line = page.locator("#unsent");
		await line.getByText(state === "failed" ? messageNotSent : messageMayRepeat, { exact: true }).waitFor();
		await line.getByRole("button", { name: label }).click();
		await line.locator(".line-acts button").click();
		await page.getByText(messageDiscard, { exact: true }).click();
	}
	const pressed = await page.evaluate(() => notices.pressed.join());
	if (pressed !== "retry,discard,retry,discard") fail(`an unsent line asked for ${pressed}`);
	await page.evaluate(() => notices.refuseOps("the old link was refused"));
	await page.locator(".ops-head", { hasText: "the old link was refused" }).waitFor();

	// Operations is left only for a room that opened, and dismissing is final.
	await page.evaluate(() => notices.keepJoin());
	const row = page.locator(".join-refusal-row");
	for (const [opened, shows] of [[false, 0], [true, 1]] as const) {
		await row.getByRole("button", { name: retryJoin }).click();
		await page.evaluate((opened) => notices.retried(opened), opened);
		await page.waitForFunction(() => document.querySelector(".join-refusal-row [data-busy]") == null);
		const seen = await page.evaluate(() => notices.shows);
		if (seen !== shows) fail(`a retry that ${opened ? "opened" : "failed"} left Operations ${seen} times`);
	}
	// The same answer again is read out again, so its words go while it is asked.
	const reason = row.locator("[role=alert]");
	await reason.getByText("The route broke.").waitFor();
	await row.getByRole("button", { name: retryJoin }).click();
	await row.locator("[data-busy]").waitFor();
	if (await reason.innerText() !== "") fail("a refused join kept its old reason while it was asked for again");
	await page.evaluate(() => notices.refuseRetry());
	await reason.getByText("The route broke.").waitFor();
	// A wait bars the retry and leaves the keyboard on it. The browser drops the
	// keyboard from a disabled button only at its next frame, so ask for both.
	const again = row.getByRole("button", { name: retryJoin });
	await again.focus();
	await page.evaluate(() => notices.waitJoin());
	await row.locator('button[aria-disabled="true"]').waitFor().catch(() => fail("a wait left the retry open"));
	const kept = await again.evaluate((button: HTMLButtonElement) =>
		document.activeElement === button && !button.disabled
	);
	if (!kept) fail("a wait took the keyboard off the retry");
	// The join card's words stay in place as the wait ends, so a screen reader
	// hears them once.
	await show({ joinCard: true });
	const joinSaid = page.locator("#joinCard [role=alert]");
	const node = await joinSaid.elementHandle();
	if (await page.locator("#joinCard .retry-countdown").count() !== 1) fail("the join card counts no wait down");
	await minutePasses();
	await page.locator("#joinCard .retry-countdown").waitFor({ state: "detached" });
	if (!await joinSaid.evaluate((now, before) => now === before, node)) {
		fail("the join card said its refusal afresh when the wait ended");
	}
	await show({ joinCard: false });
	await row.getByRole("button", { name: dismissJoinRefusal("plans") }).click();
	await row.waitFor({ state: "detached" });
	await phoneJoins(browser, `http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/phone`, errors);
	if (errors.length !== 0) fail(`the page threw: ${errors.join("; ")}`);
	console.log("PASS: late refusals become notices, hidden notices wait, and a refused join retries and dismisses");
} finally {
	deadline.clear();
	await browser?.close();
	await front?.shutdown();
	await Deno.remove(out, { recursive: true });
}
