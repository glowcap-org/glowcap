// Refusals whose place on screen is covered, or put away and opened again.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { archiveDoorOpen } from "../../lib/text/archive.ts";
import { archiveHistoryTitle, historyShareRefused } from "../../lib/text/conversation_card.ts";
import { archiveShareWith, composerJoinRefused, directReconnectRefused, modalClose } from "../../lib/text/controls.ts";
import { operatorLinkRemove, operatorRevokeAsk } from "../../lib/text/operator.ts";
import { recoveryTitle } from "../../lib/text/recovery.ts";
import { recoveryKeep, recoveryLetGoMany, recoveryLetGoOf, recoveryPickUp } from "../../lib/text/recovery_list.ts";
import { ticksChosen } from "../../lib/text/ticks.ts";
import { sessionConfirmKeep } from "../../lib/text/session.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

const WHY = "the route broke";

export async function coveredRefusals(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	// A refused rejoin or reconnect is said where it was pressed, and in a
	// notice as well once the rooms list covers it or the reader is elsewhere.
	for (
		const [way, said] of [["#rejoin", composerJoinRefused("annex", "")], [
			"#reconnect",
			directReconnectRefused("cy", ""),
		]]
	) {
		for (const state of ["shown", "hidden", "moved"] as const) {
			await show({ rejoin: "shown" });
			await page.click(`${way} button`);
			await show({ rejoin: state });
			await page.evaluate((why) => notices.refuseActs(why), WHY);
			if (state !== "shown") await page.locator(".toast-text", { hasText: said.trim() }).waitFor();
			else {
				await page.locator(way).getByText(WHY).waitFor();
				if (await page.locator(".toast").count() > 0) fail(`a refusal in ${way} on screen was also a notice`);
			}
			await show({ rejoin: "gone" });
			await gone();
		}
	}
}

/** Several unfinished changes go with one answer, and one that cannot go holds
 * back no other and says why on its own row. */
export async function severalChanges(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
) {
	await show({ late: "recoverySeveral" });
	const card = page.getByRole("dialog");
	const rows = card.locator("#sessionRecoveryList > li");
	const all = card.locator("#recoveryChooseAll");
	const ask = card.locator("#recoveryLetGoChosen");
	const chosen = (count: number) => card.getByText(ticksChosen(count), { exact: true }).waitFor();
	await all.click();
	await chosen(3);
	await ask.click();
	await card.getByText(recoveryLetGoMany.unknown(3)).waitFor();
	if (await ask.count() > 0) fail("the act stayed beside the question it asked");
	await card.getByRole("button", { name: recoveryKeep, exact: true }).click();
	await ask.waitFor();
	await rows.nth(0).getByRole("checkbox").uncheck();
	await chosen(2);
	await all.click();
	await chosen(3);
	await ask.click();
	await card.getByRole("button", { name: recoveryLetGoOf(3), exact: true }).click();
	await card.getByRole("heading", { name: recoveryTitle(1) }).waitFor()
		.catch(() => fail("a change that waits for its answer held back the others"));
	if (await rows.getAttribute("data-operation") !== "stuck") fail("the wrong change stayed");
	if (await ask.count() > 0) fail("a change being let go was offered to be let go again");
	await page.waitForFunction(() => document.activeElement?.id === "recoveryChooseAll")
		.catch(() => fail("letting several changes go lost the keyboard's place"));
	await page.evaluate((why) => notices.refuseActs(why), WHY);
	await rows.getByText(WHY).waitFor();
	await chosen(1);
	await page.keyboard.press("Escape");
	await page.locator("dialog[open]").waitFor({ state: "detached" });
	await show({ late: null });
}

/** A refusal goes with the question or the card it was drawn on. */
export async function putAwayRefusals(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	// An operator's refused question stands with its reason until it is put away.
	await show({ late: "operator" });
	const row = page.locator("#late");
	const ask = row.getByRole("button", { name: operatorRevokeAsk, exact: true });
	const commit = row.getByRole("button", { name: operatorLinkRemove, exact: true });
	await ask.click();
	await commit.click();
	await page.evaluate((why) => notices.refuseActs(why), WHY);
	await row.getByText(WHY).waitFor();
	if (!await commit.isVisible()) fail("a refused operator act closed its question");
	await row.getByRole("button", { name: sessionConfirmKeep, exact: true }).click();
	await commit.waitFor({ state: "detached" });
	if (await row.getByText(WHY).count() > 0) fail("a refusal outlived the operator question it answered");
	await show({ late: null });
	// Nor does the session's data card open again on what it refused while closed.
	await show({ late: "sessionData" });
	await page.click("#stateClearAsk");
	await page.click("#stateClear");
	await page.keyboard.press("Escape");
	await page.locator("dialog[open]").waitFor({ state: "detached" });
	await page.evaluate((why) => notices.refuseActs(why), WHY);
	await page.locator(".toast-text", { hasText: WHY }).waitFor();
	await gone();
	await page.click("#dataOpen");
	await page.locator("#stateImport").waitFor();
	if (await page.locator("dialog").getByText(WHY).count() > 0) {
		fail("the session's data card opened with an old refusal");
	}
	await show({ late: null });
	// A change picked up from its card is refused after the card closes, whether
	// the refusal leaves the change open or ends it.
	for (const why of [WHY, "nobody can say"]) {
		await show({ late: "recovery" });
		await page.getByRole("button", { name: recoveryPickUp, exact: true }).click();
		await page.keyboard.press("Escape");
		await page.locator("dialog[open]").waitFor({ state: "detached" });
		await page.evaluate((said) => notices.refuseActs(said), why);
		await page.locator(".toast-text", { hasText: why }).waitFor()
			.catch((error) => fail(`a change refused behind its closed card was not said: ${error}`));
		if (await page.locator(".toast").count() !== 1) fail("one refused change raised more than one notice");
		await gone();
		await page.click("#recoveryOpen");
		await page.getByRole("button", { name: recoveryPickUp, exact: true }).waitFor();
		if (await page.locator("dialog").getByText(why).count() > 0) {
			fail("the card of unresolved changes opened with an old refusal");
		}
		await page.keyboard.press("Escape");
		await show({ late: null });
	}
	// A history hand-over refused behind its closed card is not on the next one.
	for (const place of ["room", "direct"]) {
		await show({ acts: true });
		const doors = page.getByRole("button", { name: archiveDoorOpen });
		const door = place === "room"
			? doors.first()
			: page.locator("#direct").getByRole("button", { name: archiveDoorOpen });
		const card = page.getByRole("dialog", { name: archiveHistoryTitle });
		await door.click();
		await card.waitFor();
		if (place === "room") {
			await page.getByLabel(archiveShareWith).fill("bo");
			await page.getByLabel(archiveShareWith).press("Enter");
		} else await page.click("#convcardShareArchive");
		await card.getByRole("button", { name: modalClose }).first().click();
		await card.waitFor({ state: "detached" });
		await page.evaluate((why) => notices.refuseActs(why), WHY);
		const said = historyShareRefused(place === "room" ? "bo" : "cy", WHY);
		await page.locator(".toast-text", { hasText: said }).waitFor();
		await gone();
		await door.click();
		await card.waitFor();
		if (await card.getByText(WHY).count() > 0) fail(`the ${place}'s history card opened with an old refusal`);
		await show({ acts: false });
	}
}
