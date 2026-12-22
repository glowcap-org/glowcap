// The shipped notice components in a real browser, where their effects and
// timers run. A refusal whose control has gone is raised as a notice, one still
// on screen is not, and a notice keeps its time while its tab is hidden.
import { Buffer } from "node:buffer";
import { type Browser, chromium } from "playwright";
import type { NoticesPage } from "../page/notices_fixture.tsx";
import type { PhonePage } from "../page/phone_join_fixture.tsx";
import type { LateControl } from "../page/late_controls.tsx";
import { keptForms } from "../page/kept_forms.ts";
import { leftSaves } from "../page/left_saves.ts";
import { dismissJoinRefusal, retryCountdown, retryJoin, roomRefused } from "../../lib/text/admission.ts";
import {
	accessChangeRefused,
	archiveHistoryTitle,
	archiveShareWith,
	closeDmRefused,
	composerJoinRefused,
	historyShareRefused,
	invitationDeclineRefused,
	invitationTakeRefused,
	kickRefused,
	leaveRefused,
	messageRetry,
	messageSendAgain,
	operationsLinksRefused,
	pressRefused,
	profileRefused,
	publishRefused,
	roomAccessRefused,
	standingAway,
	standingRefused,
} from "../../lib/text/controls.ts";
import { refusalText } from "../../lib/text/failure.ts";
import { archiveNeedsPeerLink, historyKeepLabel } from "../../lib/text/settings.ts";
import { historyUseSessionArchive, sessionDataClearLocalCommit } from "../../lib/text/session_settings.ts";
import { managedAccessText } from "../../lib/text/managed_access.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import { operatorLinkRemove, operatorRemoveAsk } from "../../lib/text/operator.ts";
import { peeringPublish } from "../../lib/text/ops.ts";
import { archiveDoorOpen } from "../../lib/text/archive.ts";
import {
	memberProfileText,
	messageDiscard,
	messageMayRepeat,
	messageNotSent,
	rowDeclineInvitation,
	rowLeave,
	rowTakeInvitation,
	standingWhyLabel,
} from "../../lib/text/conversation.ts";
import { moderationKick, moderationKickAsk } from "../../lib/text/room_authority.ts";
import { fail } from "../support/fail.ts";
import { ROOT } from "../support/paths.ts";

declare const notices: NoticesPage;
declare const phone: PhonePage;

const deadline = setTimeout(() => fail("notices proof timed out after 60s"), 60_000);
const out = await Deno.makeTempDir({ prefix: "rooms-notices-" });
let browser: Browser | null = null;
let front: Deno.HttpServer | null = null;
try {
	const [script, phoneScript] = await Promise.all(["notices_fixture", "phone_join_fixture"].map(async (name) => {
		const built = await new Deno.Command(Deno.execPath(), {
			args: [
				"bundle",
				`--config=${ROOT}apps/rooms/deno.json`,
				"--platform=browser",
				`--output=${out}/${name}.js`,
				`${ROOT}apps/rooms/test/page/${name}.tsx`,
			],
			stdout: "piped",
			stderr: "piped",
		}).output();
		if (!built.success) fail(new TextDecoder().decode(built.stderr));
		return await Deno.readFile(`${out}/${name}.js`);
	}));
	const tokens = await Deno.readFile(`${ROOT}ui/tokens.css`);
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
			const src = pathname === "/phone" ? "/phone.js" : "/page.js";
			return new Response(
				`<!doctype html><link rel="stylesheet" href="/tokens.css"><div id="app"></div><script type="module" src="${src}"></script>`,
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
	const show = (patch: Parameters<NoticesPage["show"]>[0]) => page.evaluate((patch) => notices.show(patch), patch);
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
	// Leaving starts a timer of its own once the page has drawn it, so the time
	// passes in steps with a drawn frame between them.
	const minutePasses = async () => {
		for (let step = 0; step < 4; step++) {
			await page.clock.runFor(15_000);
			await page.evaluate(() =>
				new Promise<void>((drawn) => {
					const { port1, port2 } = new MessageChannel();
					port1.onmessage = () => drawn();
					port2.postMessage(null);
				})
			);
		}
	};
	const gone = async () => {
		await minutePasses();
		await page.waitForFunction(() => document.querySelector(".toast") == null);
	};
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
	await page.getByRole("button", { name: archiveNeedsPeerLink }).click();
	if (await page.evaluate(() => notices.closed) !== 0) fail("the way to Settings closed a card still at work");
	await refuseActs();
	await page.waitForFunction(() => notices.closed === 1);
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
	await page.click(`#late button:text-is("${operatorRemoveAsk}")`);
	await page.click(`#late button:text-is("${operatorLinkRemove}")`);
	await page.click("#putAway");
	await page.mouse.move(1200, 700);
	await refuseActs();
	await raised(pressRefused(operatorLinkRemove, "", "plans").trim());
	await show({ late: null });
	await gone();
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
	await page.locator("#seated").getByRole("button", { name: "Check" }).click();
	await typed("after another act,", "");
	await refuseActs();
	await show({ seated: false });
	await gone();
	await keptForms(page, show);
	await gone();
	await leftSaves(page, show, gone);
	await gone();
	// A refused rejoin is said under the field, and in a notice as well once the
	// rooms list covers it.
	for (const state of ["shown", "hidden"] as const) {
		await show({ rejoin: "shown" });
		await page.click("#rejoin button");
		await show({ rejoin: state });
		await refuseActs();
		if (state === "hidden") await raised(composerJoinRefused("annex", "").trim());
		else {
			await page.locator("#rejoin").getByText("the route broke").waitFor();
			if ((await texts()).length > 0) fail("a rejoin refusal on screen was also a notice");
		}
		await show({ rejoin: "gone" });
		await gone();
	}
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
	for (const each of await page.getByRole("button", { name: moderationKickAsk }).all()) await each.click();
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
	const access = accessChangeRefused(managedAccessText.revokedName, "");
	const late: Record<Exclude<LateControl, "accessName">, readonly [presses: readonly string[], said: string]> = {
		operator: [
			[`#late button:text-is("${operatorRemoveAsk}")`, `#late button:text-is("${operatorLinkRemove}")`],
			pressRefused(operatorLinkRemove, "", "plans"),
		],
		history: [["#keepHistoryToggle"], pressRefused(historyKeepLabel, "")],
		archive: [[`text="${historyUseSessionArchive}"`], pressRefused(historyUseSessionArchive, "")],
		sessionData: [["#stateClearAsk", "#stateClear"], pressRefused(sessionDataClearLocalCommit, "")],
		directory: [["#dircardLeaveAsk", "#dircardLeave"], leaveRefused("directory", "")],
		direct: [[".dms .room-leave"], closeDmRefused("cy", "")],
		profile: [
			[`text="${memberProfileText.add}"`, `text="${memberProfileText.save}"`],
			profileRefused("lobby", ""),
		],
		bridge: [[`text="Link to IRC"`], pressRefused("Link to IRC", "")],
		peering: [[`#late button:text-is("${peeringPublish}")`], publishRefused("plans", "")],
		accessRow: [[`dialog button:text-is("${managedAccessText.remove}")`], access],
		accessCard: [[`dialog button:text-is("${managedAccessText.remove}")`], access],
		share: [
			[`text="${managedAccessText.giveUpControl}"`],
			accessChangeRefused(managedAccessText.held, ""),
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
	// On a phone the list covers the card that asks, so the list or a notice
	// answers. A room holding a line not sent asks on its card before it is left.
	for (const kind of ["wait", "broken"]) {
		const small = await browser.newPage({ viewport: { width: 390, height: 800 } });
		small.setDefaultTimeout(10_000);
		small.on("pageerror", (error) => errors.push(String(error)));
		await small.goto(`http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/phone?kind=${kind}`);
		await small.click("#newRoomBtn").catch((error) => fail(`the phone page: ${errors.join("; ") || error}`));
		await small.keyboard.type("plans");
		await small.keyboard.press("Enter");
		const answer = kind === "wait" ? small.locator("#rail .join-refusal-row") : small.locator(".toast-text", {
			hasText: roomRefused("plans", "").trim(),
		});
		await answer.waitFor().catch(async () =>
			fail(`a refused join (${kind}) said nothing over the list: ${await small.locator("body").innerText()}`)
		);
		if (kind === "wait" && await small.locator(".toast-text").count() > 0) {
			fail("the list and a notice both said it");
		}
		await small.getByRole("button", { name: rowLeave("#lobby", "", false) }).first().click({ force: true });
		await small.waitForFunction(() => phone.asked.length > 0);
		const asked = await small.evaluate(() => phone.asked.join());
		if (asked !== "about true") fail(`leaving a room with a line not sent asked for ${asked}`);
		await small.close();
	}
	// A server too busy to say when says so on the address, since there is no
	// wait to count down.
	const busy = await browser.newPage();
	busy.setDefaultTimeout(10_000);
	busy.on("pageerror", (error) => errors.push(String(error)));
	await busy.goto(`http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/phone?kind=busy`);
	await busy.locator("#joinAddressField").fill("127.0.0.1:9999")
		.catch((error) => fail(`the join card: ${errors.join("; ") || error}`));
	await busy.click("#joinBtn");
	await busy.locator("#joinForm [role=alert]", { hasText: refusalText(new RoomsError("admission-busy", "")) })
		.waitFor().catch(async () => fail(`a busy server said nothing: ${await busy.locator("body").innerText()}`));
	await busy.close();
	// A room that opens says nothing of the wait another room met meanwhile.
	const desk = await browser.newPage();
	desk.setDefaultTimeout(10_000);
	desk.on("pageerror", (error) => errors.push(String(error)));
	await desk.goto(`http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/phone?kind=lands`);
	const name = desk.locator("#joinForm input[name=room]");
	await name.fill("plans").catch((error) => fail(`the join card: ${errors.join("; ") || error}`));
	await name.press("Enter");
	await desk.evaluate(() => document.querySelector<HTMLFormElement>("#joinForm")?.requestSubmit());
	await desk.locator("#joinForm .join-fields[inert]").waitFor();
	await desk.evaluate(() => phone.land());
	await desk.locator("#joinForm").waitFor({ state: "detached" });
	await desk.evaluate(() => new Promise((drawn) => requestAnimationFrame(() => setTimeout(drawn))));
	const joins = await desk.evaluate(() => phone.joins);
	if (joins !== 1) fail(`pressing Enter twice asked for ${joins} rooms`);
	const blamed = await desk.locator(".toast-text").allInnerTexts();
	if (blamed.length > 0) fail(`a room that opened was called refused: ${JSON.stringify(blamed)}`);
	await desk.close();
	if (errors.length !== 0) fail(`the page threw: ${errors.join("; ")}`);
	console.log("PASS: late refusals become notices, hidden notices wait, and a refused join retries and dismisses");
} finally {
	clearTimeout(deadline);
	await browser?.close();
	await front?.shutdown();
	await Deno.remove(out, { recursive: true });
}
