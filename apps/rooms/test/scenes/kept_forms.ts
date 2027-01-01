// What a half-written form does when its card closes or its connection breaks:
// a card asks before it drops typed words and never over an untouched form, and
// an answer to an agent is still in its field once the agent can be reached.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { memberProfileText } from "../../lib/text/member_card.ts";
import { refusalText } from "../../lib/text/failure.ts";
import { liveAnswerRefused } from "../../lib/text/live.ts";
import {
	liveAnswerField,
	liveAnswerSend,
	liveAnswerUnconfirmed,
	liveAnswerUnsent,
	liveDecline,
} from "../../lib/text/live_opened.ts";
import { unsavedSavingLead } from "../../lib/text/page.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

export async function keptForms(page: Page, show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>) {
	const keep = page.locator("#settingsUnsavedKeep");
	const discard = page.locator("#settingsUnsavedDiscard");
	const waiting = (what: string) => (error: unknown) => fail(`${what}: ${error}`);
	const unasked = async (what: string) => {
		if (await keep.count() > 0) fail(`${what} was asked about`);
	};

	const card = page.locator("#membercardTitle");
	const add = page.getByRole("button", { name: memberProfileText.add, exact: true });
	const about = page.locator("#roomProfileAbout");
	await show({ ownCard: true });
	await add.click().catch(waiting("the reader's own card offers no introduction"));
	await page.keyboard.press("Escape");
	await card.waitFor({ state: "detached" }).catch(waiting("an untouched introduction held its card"));
	await unasked("an untouched introduction");
	await show({ ownCard: false });
	// One changed elsewhere under the open form is not this reader's edit.
	await show({ ownCard: true });
	await add.click();
	await page.evaluate(() => document.getElementById("introducedElsewhere")?.click());
	await page.keyboard.press("Escape");
	await card.waitFor({ state: "detached" })
		.catch(waiting("an introduction changed elsewhere held an untouched form"));
	await unasked("an untouched introduction changed elsewhere");
	await show({ ownCard: false });
	await show({ ownCard: true });
	await add.click();
	await about.fill("Keeps bees");
	for (const leave of ["Escape", "#membercardClose", "#membercardDirectory"]) {
		await (leave === "Escape" ? page.keyboard.press(leave) : page.click(leave));
		await keep.click().catch(waiting(`${leave} dropped an introduction unasked`));
		await keep.waitFor({ state: "detached" });
		if (await about.inputValue() !== "Keeps bees") fail(`staying after ${leave} lost the introduction`);
	}
	// One being saved is waited for. Refused, it stays to say why.
	await page.getByRole("button", { name: memberProfileText.save, exact: true }).click();
	const place = await page.evaluateHandle(() => document.activeElement);
	for (let press = 0; press < 3; press++) await page.keyboard.press("Escape");
	await page.waitForTimeout(50);
	if (!await place.evaluate((was) => was === document.activeElement && was !== document.body)) {
		fail("a card the browser closed over a save came back somewhere else");
	}
	await page.evaluate(() => notices.refuseActs("the route broke"));
	await page.locator(".member-profile-form").getByText("the route broke").waitFor()
		.catch(waiting("a refused introduction did not say why"));
	await unasked("an introduction being saved");
	// The browser closes a card itself on a repeated Escape. It comes back, asks
	// what it would have asked, and keeps the reader in their field.
	await about.focus();
	for (let press = 0; press < 8; press++) {
		await page.keyboard.press("Escape");
		await (press % 2 === 0 ? keep.waitFor() : keep.waitFor({ state: "detached" }))
			.catch(waiting(`Escape pressed ${press + 1} times lost the card's question`));
		if (!await about.isVisible()) fail(`Escape pressed ${press + 1} times closed a card with unsaved words`);
	}
	if (!await about.evaluate((field) => field === document.activeElement)) fail("staying lost the reader's place");
	// A save that goes unanswered does not hold the reader for good.
	await page.getByRole("button", { name: memberProfileText.save, exact: true }).click();
	await page.click("#membercardClose");
	await page.waitForTimeout(500);
	await unasked("a save that has only begun to wait");
	await page.getByText(unsavedSavingLead).waitFor().catch(waiting("closing over a long save asked nothing"));
	await discard.click();
	await card.waitFor({ state: "detached" }).catch(waiting("discarding an introduction left its card"));
	await page.evaluate(() => notices.landActs());
	await show({ ownCard: false });

	const nick = page.getByLabel("Nick", { exact: true });
	const closed = page.locator("#seatedClosed");
	const close = () => page.locator("#seatedClose").click();
	await show({ seated: true });
	await nick.waitFor();
	await close();
	await closed.waitFor().catch(waiting("an untouched bridge form held its card"));
	await show({ seated: false });
	await show({ seated: true });
	await nick.fill("typed-nick");
	await close();
	await keep.click().catch(waiting("closing dropped bridge details unasked"));
	if (await nick.inputValue() !== "typed-nick") fail("staying lost the bridge details");
	const seated = page.locator("#seated");
	const sendLink = seated.locator("#convcardBridgeAct-link");
	await sendLink.click();
	await page.evaluate(() => notices.refuseActs("the name is taken"));
	await seated.getByText("the name is taken").waitFor().catch(waiting("a refused bridge form said nothing"));
	// The bridge puts the earlier identity back after a refusal, and declares
	// the form again for it.
	const declared = await page.locator("#convcardBridgeState").textContent();
	await page.click("#seatEnd");
	await page.click("#seatNext");
	await page.waitForFunction(
		(before) => document.querySelector("#convcardBridgeState")?.textContent !== before,
		declared,
	).catch(waiting("a new seat did not declare its form again"));
	if (await seated.getByText("the name is taken").count() === 0) {
		fail("declaring the form again hid why the change was refused");
	}
	await nick.fill("another-nick");
	if (await seated.getByText("the name is taken").count() > 0) {
		fail("a bridge form kept a refusal over changed details");
	}
	// The bridge's way out stops a send under way from its own button, and the
	// refusal that follows is what was asked for.
	const cancel = seated.getByRole("button", { name: "Cancel link", exact: true });
	await sendLink.click();
	await seated.locator("#convcardBridgeStop:enabled").waitFor()
		.catch(waiting("a bridge form being sent offered no way to stop it"));
	if (await cancel.count() !== 1) fail("a bridge form being sent drew its way out twice");
	await cancel.click();
	await page.evaluate(() => notices.landLastAct());
	await page.waitForFunction(() => document.querySelector("#convcardBridgeStop:enabled") == null)
		.catch(waiting("a stopped bridge form kept waiting"));
	await page.evaluate(() => notices.refuseActs("this link was cancelled"));
	await seated.locator("#convcardBridgeAct-cancel").waitFor()
		.catch(waiting("a stopped bridge form did not offer its acts again"));
	if (await page.getByText("this link was cancelled").count() > 0) {
		fail("stopping a bridge form was reported as a failure");
	}
	if (await nick.inputValue() !== "another-nick") fail("stopping a bridge form lost its details");
	await sendLink.click();
	await page.evaluate(() => notices.landActs());
	await seated.locator("#convcardBridgeAct-cancel").waitFor().catch(waiting("a taken bridge form kept waiting"));
	await close();
	await closed.waitFor().catch(waiting("bridge details already taken asked before closing"));
	await show({ seated: false });
	await show({ seated: true });
	await nick.fill("another-nick");
	await sendLink.click();
	await close();
	await page.evaluate(() => notices.landActs());
	await closed.waitFor().catch(waiting("bridge details that were taken held their card"));
	await unasked("a bridge form being sent");
	await show({ seated: false });

	// Staying in the room answers the question the card opened with, and no more.
	await show({ leaveCard: true });
	await page.locator("#convcardLeaveStay").waitFor().catch(waiting("the leave mark opened a card that did not ask"));
	await page.locator("#convcardCapabilitiesTab").click();
	const link = page.locator("#convcardManagerTake");
	await link.fill("pasted-link");
	await page.locator("#convcardAboutTab").click();
	await page.locator("#convcardLeaveStay").click();
	await page.locator("#convcardLeaveAsk").waitFor().catch(waiting("staying left the question up"));
	if (await link.inputValue() !== "pasted-link") fail("staying in the room lost a pasted link");
	if (await page.locator("#convcardLeaveStay").count() > 0) fail("the card asked about leaving again after staying");
	await show({ leaveCard: false });
	// Rooms goes back in by itself, and a link typed meanwhile stays in its field.
	await show({ leaveCard: true });
	await page.locator("#convcardCapabilitiesTab").click();
	const wayIn = page.locator("#convcardRecoveryLink");
	const pressed = (id: string) => page.evaluate((id) => document.getElementById(id)?.click(), id);
	await pressed("roomLost");
	await wayIn.fill("fresh-link").catch(waiting("a room out of reach offered no way back"));
	await pressed("roomReturning");
	await page.waitForTimeout(50);
	if (await wayIn.inputValue().catch(() => null) !== "fresh-link") fail("a room coming back took a typed link");
	await pressed("roomLost");
	await wayIn.fill("");
	await pressed("roomReturning");
	await wayIn.waitFor({ state: "detached" }).catch(waiting("a room coming back asked for a link at once"));
	await show({ leaveCard: false });
	// The browser's Back can put another room on the card, which was not asked.
	await show({ leaveCard: true });
	await page.locator("#convcardLeaveStay").waitFor();
	await page.evaluate(() => notices.showOtherRoom());
	await page.locator("#convcardTitle", { hasText: "cellar" }).waitFor();
	await page.locator("#convcardLeaveAsk").waitFor().catch(
		waiting("the question about leaving moved to another room"),
	);
	await show({ leaveCard: false });

	const answer = page.getByLabel(liveAnswerField);
	const send = page.locator("#question").getByRole("button", { name: liveAnswerSend });
	await show({ question: "reached" });
	await answer.fill("the usual");
	await show({ question: "cut off" });
	if (await answer.inputValue().catch(() => null) !== "the usual") fail("a broken connection took a written answer");
	if (!await send.isDisabled()) fail("an answer nobody can receive could be sent");
	await answer.fill("the usual one");
	await show({ question: "reached" });
	await send.click();
	const sent = await page.evaluate(() => notices.pressed.splice(0));
	if (!sent.join().includes("the usual one")) fail(`the agent was sent ${JSON.stringify(sent)}`);
	await show({ question: "settled" });
	if (await answer.count() > 0) fail("a question that ended still took an answer");
	if (await page.getByText(liveAnswerUnsent).count() > 0) fail("an answer that was sent was called unsent");
	// Refused after the question ended, the words come back and a notice says why.
	const inWriting = page.locator("#question .live-answer", { hasText: "the usual one" }).getByText(liveAnswerUnsent);
	await page.evaluate(() => notices.refuseActs("Somebody else answered."));
	await inWriting.waitFor().catch(waiting("an answer refused after its question ended lost its words"));
	await page.getByText(liveAnswerRefused(refusalText(new Error("Somebody else answered.")))).waitFor()
		.catch(waiting("an answer refused after its question ended was not said"));
	await show({ question: null });
	// One that ends before the answer is sent leaves the words to be copied.
	await show({ question: "reached" });
	await answer.fill("the usual");
	await show({ question: "settled" });
	await page.locator("#question .live-answer", { hasText: "the usual" }).getByText(liveAnswerUnsent).waitFor()
		.catch(waiting("a question that ended took the words with it"));
	await show({ question: null });

	// Closing the agent's own view asks too, and a reopened one starts clean.
	const view = page.locator(".live-opened");
	await show({ question: "in its view" });
	await answer.waitFor().catch(waiting("the agent's view shows no answer field"));
	await page.keyboard.press("Escape");
	await view.waitFor({ state: "detached" }).catch(waiting("an unwritten answer held its view"));
	await unasked("an unwritten answer");
	await show({ question: null });
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await page.keyboard.press("Escape");
	await keep.click().catch(waiting("closing the agent's view dropped an answer unasked"));
	if (await answer.inputValue() !== "the usual") fail("staying lost the answer");
	await page.keyboard.press("Escape");
	await discard.click();
	await view.waitFor({ state: "detached" }).catch(waiting("discarding an answer left its view"));
	await page.locator("#turnOpen").click();
	await answer.waitFor();
	if (await answer.inputValue() !== "") fail("a view opened again held the answer discarded with it");
	await show({ question: null });

	// A break in the connection takes the record and its field away. The view
	// shows the words meanwhile, asks before it drops them, and gives them back.
	const words = view.locator(".live-answer", { hasText: "the usual" });
	const press = (id: string) => page.evaluate((id) => document.getElementById(id)?.click(), id);
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await press("turnLose");
	await words.waitFor().catch(waiting("a broken connection took the words out of sight"));
	await page.keyboard.press("Escape");
	await keep.click().catch(waiting("a cut-off view dropped an answer unasked"));
	await press("turnRelink");
	await answer.waitFor().catch(waiting("the question did not come back with the connection"));
	if (await answer.inputValue() !== "the usual") fail("the connection came back without the answer");
	if (await words.count() > 0) fail("an answer in its field was shown twice");
	await show({ question: null });
	// A turn within another is not read again, so its words stay to be copied.
	await show({ question: "in a view within it" });
	await answer.fill("the usual");
	await press("turnRelink");
	await words.waitFor().catch(waiting("a turn that did not come back took the words with it"));
	await show({ question: null });

	// One the agent took stays in its field until the turn says so. It is not
	// sent twice, and closing over it drops nothing.
	const sendInView = view.getByRole("button", { name: liveAnswerSend });
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await sendInView.click();
	await page.evaluate(() => notices.landActs());
	await page.waitForTimeout(50);
	if (await sendInView.isEnabled()) fail("an answer the agent took could be sent again");
	await page.keyboard.press("Escape");
	await view.waitFor({ state: "detached" }).catch(waiting("an answer the agent took held its view"));
	await unasked("an answer the agent took");
	await show({ question: null });
	// A break after it was sent does not make it unsent.
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await sendInView.click();
	await page.evaluate(() => notices.landActs());
	await press("turnLose");
	await words.waitFor().catch(waiting("a broken connection took a sent answer out of sight"));
	if (await view.getByText(liveAnswerUnsent).count() > 0) fail("a break called a sent answer unsent");
	await press("turnRelink");
	await answer.waitFor().catch(waiting("the question did not come back after a sent answer"));
	if (await sendInView.isEnabled()) fail("an answer sent before a break could be sent again from its view");
	await page.keyboard.press("Escape");
	await view.waitFor({ state: "detached" }).catch(waiting("an answer sent before a break held its view"));
	await unasked("an answer sent before a break");
	await show({ question: null });
	// Refused during the break, it is unsent again.
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await sendInView.click();
	await press("turnLose");
	await words.waitFor();
	await page.evaluate(() => notices.refuseActs("The agent went away."));
	await view.getByText(liveAnswerUnsent).waitFor().catch(waiting("an answer refused during a break stayed sent"));
	await press("turnRelink");
	await answer.waitFor();
	if (!await sendInView.isEnabled()) fail("an answer refused during a break could not be sent again");
	await page.keyboard.press("Escape");
	await keep.click().catch(waiting("an answer refused during a break was dropped unasked"));
	await show({ question: null });
	// So it is when the refusal lands after the question is back.
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await sendInView.click();
	await press("turnLose");
	await words.waitFor();
	await press("turnRelink");
	await answer.waitFor();
	if (await sendInView.isEnabled()) fail("an answer on its way before a break could be sent again after it");
	await page.evaluate(() => notices.refuseActs("The agent went away."));
	await view.getByRole("button", { name: liveAnswerSend, disabled: false }).waitFor()
		.catch(waiting("an answer refused after a break could not be sent again"));
	await show({ question: null });
	// The request says why its last press was refused, not an earlier one.
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await sendInView.click();
	await page.evaluate(() => notices.refuseActs("The answer was refused."));
	await view.getByText("The answer was refused.").waitFor().catch(waiting("a refused answer did not say why"));
	await view.getByRole("button", { name: liveDecline, exact: true }).click();
	await page.evaluate(() => notices.refuseActs("The decline was refused."));
	await view.getByText("The decline was refused.").waitFor().catch(waiting("a refused decline did not say why"));
	if (await view.getByText("The answer was refused.").count() > 0) {
		fail("a refused decline still said why the answer was");
	}
	if (!await sendInView.isEnabled()) fail("a refused decline held the answer");
	await show({ question: null });
	// One still being sent lets the view close, and a refusal after that is said.
	await show({ question: "in its view" });
	await answer.fill("the usual");
	await sendInView.click();
	await page.keyboard.press("Escape");
	await view.waitFor({ state: "detached" }).catch(waiting("an answer being sent held its view"));
	await page.evaluate(() => notices.refuseActs("The agent went away."));
	await page.getByText(liveAnswerRefused(refusalText(new Error("The agent went away.")))).waitFor()
		.catch(waiting("an answer refused after its view closed was not said"));
	await show({ question: null });

	// A break in the connection after the line went out neither offers the
	// answer again nor takes away that nothing confirmed it.
	const seat = page.locator("#seat");
	await show({ question: "in its thread" });
	await answer.fill("the usual");
	await send.click();
	await page.evaluate(() => notices.landActs());
	await seat.click();
	await seat.click();
	await page.waitForTimeout(50);
	if (await send.isEnabled()) fail("an answer sent before a break could be sent again after it");
	await page.getByText(liveAnswerUnconfirmed).waitFor({ timeout: 15_000 })
		.catch(waiting("an answer nothing confirmed did not say so after a break"));
	// Taken after all, the same words are not called unsent beside it.
	await page.click("#threadAnswered");
	await answer.waitFor({ state: "detached" });
	if (await page.getByText(liveAnswerUnsent).count() > 0) fail("an answer taken late was called unsent");
	await show({ question: null });
	await show({ question: "in its thread" });
	await answer.fill("the usual");
	await send.click();
	await page.click("#threadClosed");
	await page.evaluate(() => notices.refuseActs("The question closed."));
	await page.locator("#question").getByText(liveAnswerUnsent).waitFor()
		.catch(waiting("a line refused after its question ended lost its words"));
	await show({ question: null });
	// A phone's rooms list can cover the thread. A refusal then is a notice too.
	const covered = () => page.getByText(liveAnswerRefused(refusalText(new Error("The line closed."))));
	for (const hidden of [false, true]) {
		await show({ question: "in its thread" });
		await answer.fill("the usual");
		await send.click();
		await show({ hidden });
		await page.evaluate(() => notices.refuseActs("The line closed."));
		await page.locator("#question").getByText("The line closed.").waitFor();
		if (hidden) await covered().waitFor().catch(waiting("an answer refused behind the rooms list was not said"));
		else if (await covered().count() > 0) fail("an answer refused in view was also a notice");
		await show({ question: null, hidden: false });
	}
	await show({ question: "in its thread" });
	await answer.fill("the other");
	await send.click();
	await seat.click();
	await page.evaluate(() => notices.refuseActs("The thread closed."));
	await page.getByText(liveAnswerRefused(refusalText(new Error("The thread closed.")))).waitFor()
		.catch(waiting("an answer refused during a break was not said"));
	await show({ question: null });
}
