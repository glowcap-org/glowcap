// A form left while its save still runs: the reader is asked, the form lets go,
// the save holds nothing after that, and a refusal of it is said once.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import type { LeftSave } from "./left_saves.tsx";
import {
	accessChangeRefused,
	composerJoinRefused,
	operationsLinksRefused,
	pressRefused,
	roomAccessRefused,
} from "../../lib/text/controls.ts";
import { holdingsSetChanged } from "../../lib/text/operation_answers.ts";
import { unsavedSavingLead } from "../../lib/text/page.ts";
import { bridgeHasNoManagerLink } from "../../lib/text/room_authority.ts";
import { accessHoldRefused, historyPeerCommit, sessionMoveRefused } from "../../lib/text/session_settings.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

/** What is pasted into the forms. This browser opens it itself, so none of them
 * asks for a Rooms server first, and it is the session the attach card is on,
 * so attaching reloads nothing. */
export const LEFT_LINK = `ocapn://${
	"cd".repeat(64)
}.noise-relay/s/ZXhhY3Qtcm9vbQ?rendezvous-relay=ws://relay.example/relay`;
const WHY = "the route broke";
/** The refusal that stands for a change sent with no answer back. */
export const UNANSWERED = "no answer came back";

/** How a form is opened, the field it is typed into, the button that closes its
 * card, and the notice a late refusal raises. */
interface Left {
	readonly open: string;
	readonly field: string;
	readonly close: string;
	readonly said: string;
}
const card = { open: "#leftOpen", close: "#leftClose" };
const dialog = (name: string) => `.${name} .modal-head-close`;
const LEFT: Record<LeftSave, Left> = {
	manager: { ...card, field: "#convcardManagerTake", said: roomAccessRefused("lobby", WHY) },
	recovery: { ...card, field: "#convcardRecoveryLink", said: composerJoinRefused("lobby", WHY) },
	links: { ...card, field: "#opsCapabilitySet", said: operationsLinksRefused(WHY) },
	peer: {
		open: "#archivePeerOpen",
		field: "#archivePeerLink",
		close: dialog("archive-peer-modal"),
		said: pressRefused(historyPeerCommit, WHY),
	},
	hold: {
		open: "#sessionHoldOpen",
		field: "#sessionControlUri",
		close: dialog("session-hold-modal"),
		said: accessHoldRefused(WHY),
	},
	attach: {
		open: "#sessionAttachOpen",
		field: "#sharedSessionCapability",
		close: dialog("session-attach-modal"),
		said: sessionMoveRefused(WHY),
	},
	access: {
		open: "#leftOpen",
		field: "#sessionGrantLabel",
		close: dialog("session-grant-edit-modal"),
		said: accessChangeRefused("laptop", WHY),
	},
};

/** A bridged room's card links to the bridges page. Where that page is already
 * under the card, following the link drops nothing on it. */
async function bridgesLink(page: Page, show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>) {
	const typed = "libera";
	for (const over of ["/ops/irc", "/ops/operator"] as const) {
		await show({ left: over });
		await page.fill("#bridgedField", typed);
		await page.locator("#left").getByRole("link", { name: bridgeHasNoManagerLink }).click();
		const question = page.locator("#settingsUnsavedDiscard");
		if (over === "/ops/irc") {
			await page.locator('#left[data-closed="1"]').waitFor()
				.catch((error) => fail(`the bridges link did not put its card away: ${error}`));
			if (await question.count() > 0) fail("the bridges link asked about the page it stays on");
			if (await page.inputValue("#bridgedField") !== typed) {
				fail("the bridges link dropped a field it stays over");
			}
		} else {
			await question.click().catch((error) => fail(`the bridges link left another page unasked: ${error}`));
			await page.locator("#bridgedAt").getByText("/ops/irc").waitFor()
				.catch((error) => fail(`the bridges link did not go there: ${error}`));
		}
		await show({ left: null });
	}
}

export async function leftSaves(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	// Wait for React to subscribe to the pending edit before pressing the
	// still-visible control. Neither the callback nor the guard may switch early.
	await show({ late: "suspended" });
	await page.click("#replaceEdit");
	await page.waitForFunction(() => document.querySelector("#replaceEdit")?.hasAttribute("data-waiting"));
	await page.click("#pressEdit");
	await page.locator("#editAnswer", { hasText: "old clean" }).waitFor();
	await page.click("#finishEdit");
	await page.locator("#pressEdit", { hasText: "New" }).waitFor();
	await page.click("#pressEdit");
	await page.locator("#editAnswer", { hasText: "new dirty" }).waitFor();
	await show({ late: null });
	await bridgesLink(page, show);
	const question = page.locator("#settingsUnsavedDiscard");
	const texts = () => page.locator(".toast-text").allInnerTexts();
	for (const [name, { open, field, close, said }] of Object.entries(LEFT) as [LeftSave, Left][]) {
		const at = (what: string) => (error: unknown) => fail(`the ${name} form ${what}: ${error}`);
		const input = page.locator(field);
		// The operations links open on their switches, and are typed into as text.
		const form = name === "links" ? page.locator("#opsCapabilitySetForm") : input;
		const enter = async () => {
			await page.click(open).catch(at("did not open"));
			await form.waitFor().catch(at("did not open"));
		};
		const edited = async () =>
			name === "links"
				? await form.locator('[aria-checked="true"]').count() > 0
				: await input.inputValue() !== (name === "access" ? "laptop" : "");
		const typed = name === "access" ? "desk" : name === "links" ? `ROOMS-ADMIN-LISTENERS ${LEFT_LINK}` : LEFT_LINK;
		const leave = async (what: string) => {
			await page.click(close);
			await form.waitFor({ state: "detached" }).catch(at(what));
			if (await question.count() > 0) fail(`the ${name} form asked about nothing typed`);
		};

		await show({ left: name });
		await enter();
		if (name === "links") await page.click("#opsCapabilitySetEditText:enabled");
		await input.fill(typed).catch(at("takes nothing"));
		await (name === "links" ? page.click("#opsCapabilitySetSave") : input.press("Enter"));
		await page.click(close);
		await page.waitForTimeout(500);
		if (await question.count() > 0) {
			fail(`the ${name} form asked before its save had taken long: ${await page.locator("#left").innerText()}`);
		}
		await page.getByText(unsavedSavingLead).waitFor().catch(at("asked nothing over a long save"));
		await question.click();
		await form.waitFor({ state: "detached" }).catch(at("did not let go of its save"));
		await question.waitFor({ state: "detached" });

		// Opened again over the same save, it closes at once.
		await enter();
		if (await edited()) fail(`the ${name} form kept what was discarded`);
		await leave("was held by a save already left");

		// The operations links outlive their card, so theirs is refused under one
		// opened again.
		if (name === "links") await enter();
		await page.evaluate((why) => notices.refuseActs(why), WHY);
		await page.locator(".toast-text", { hasText: said }).waitFor()
			.catch(async () =>
				fail(`the ${name} form refused late, and the notices say ${JSON.stringify(await texts())}`)
			);
		if ((await texts()).length !== 1) fail(`the ${name} form's refusal raised ${JSON.stringify(await texts())}`);
		if (name !== "links") await enter();
		if (await edited()) fail(`the ${name} form took back what was discarded`);
		// The notice moves into an open dialog, so only text outside it counts.
		if (await page.getByText(WHY).count() !== await page.locator(".toast").getByText(WHY).count()) {
			fail(`the ${name} form opened on a refusal already said`);
		}
		await leave("did not close once its save had ended");
		await show({ left: null });
		await page.mouse.move(1200, 700);
		await gone();
	}
	// Another tab changed the links during a save that was refused. The form says
	// so beside the refusal, before the reader can save over them.
	await show({ left: "links" });
	await page.click(LEFT.links.open);
	await page.click("#opsCapabilitySetEditText:enabled");
	await page.fill(LEFT.links.field, `ROOMS-ADMIN-LISTENERS ${LEFT_LINK}`);
	await page.click("#opsCapabilitySetSave");
	await page.click("#leftElsewhere");
	await page.evaluate((why) => notices.refuseActs(why), WHY);
	await page.locator("#left").getByText(WHY).waitFor()
		.catch((error) => fail(`refused operations links did not say why: ${error}`));
	await page.locator("#left").getByText(holdingsSetChanged).waitFor()
		.catch((error) => fail(`operations links could be saved over another tab's unseen: ${error}`));
	await show({ left: null });
	// A save that lands closes the card it came from and not one opened since.
	const { open, field, close } = LEFT.hold;
	await show({ left: "hold" });
	await page.click(open);
	await page.fill(field, LEFT_LINK);
	await page.press(field, "Enter");
	await page.click(close);
	await question.click();
	await question.waitFor({ state: "detached" });
	await page.locator(field).waitFor({ state: "detached" });
	await page.click(open);
	await page.fill(field, "typed since");
	await page.evaluate(() => notices.landActs());
	await page.waitForTimeout(500);
	const since = await page.locator(field).inputValue({ timeout: 1000 })
		.catch(() => fail("a save left behind closed the next card when it landed"));
	if (since !== "typed since") fail(`a save left behind changed the next card to ${JSON.stringify(since)}`);
	await show({ left: null });
	// A change to an access that got no answer keeps the card a Close was
	// waiting on, since only the card says so and can ask again.
	const access = LEFT.access;
	await show({ left: "access" });
	await page.click(access.open);
	await page.fill(access.field, "desk");
	await page.press(access.field, "Enter");
	await page.click(access.close);
	await page.evaluate((why) => notices.refuseActs(why), UNANSWERED);
	await page.waitForTimeout(500);
	if (await question.count() > 0) fail("a change nobody answered let the waiting Close go on");
	if (!await page.locator(access.field).isVisible()) fail("an access card closed over a change nobody answered");
	await show({ left: null });
	// A press with nothing typed lets its card go, and its refusal is said as
	// well. One that holds the card does so for a second at most.
	for (const press of ["#convcardRoomPolicy", "#convcardCreateRoomLink"]) {
		await show({ card: true });
		await page.click(press);
		await page.click("#cardClose");
		await page.locator("#cardClosed").waitFor({ timeout: 3000 })
			.catch((error) => fail(`${press} held its card: ${error}`));
		await page.evaluate((why) => notices.refuseActs(why), WHY);
		await page.locator(".toast-text", { hasText: roomAccessRefused("atrium", WHY) }).waitFor()
			.catch((error) => fail(`the refusal of ${press} was not said: ${error}`));
		await show({ card: false });
		await gone();
	}
}
