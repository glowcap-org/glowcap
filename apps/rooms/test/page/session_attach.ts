// Attaching a browser to a durable session from Settings.
//
// Two acts wear the same form and are not the same act. Handing over a
// capability for another session moves this browser to it, and the page
// reloads onto what that session keeps. Handing over the one it is already
// holding names no change, so it makes none: no second pair to the peer, and
// no reload, which would drop what the reader has open.
//
// Both are proved here so that a bare timeout in the middle of a run says
// which browser was doing what, and so what the form said when it refused is
// read where it was shown rather than left on a page nobody looks at again.

import type { Page } from "playwright";
import { managedAccessText as text } from "../../lib/text/managed_access.ts";
import { fail } from "../support/fail.ts";

async function openAttachForm(page: Page, capability: string): Promise<void> {
	await page.click("#settingsBtn");
	await page.waitForSelector("#settingsTitle");
	await page.click("#sessionTab");
	await page.click("#sessionAttachOpen");
	await page.waitForSelector("#sessionAttachTitle");
	await page.fill("#sharedSessionCapability", capability);
}

/** What the attach form said, so a refusal is read where it was shown.
 *
 * The field draws this only while it is refusing, so its absence is the field
 * saying it accepted what it was given. Not every element the control points
 * at with `aria-describedby`: the hint beside it is always there, and reading
 * that as a refusal reports one on every attach that worked. */
function attachRefusal(page: Page): Promise<string> {
	return page.locator("#sharedSessionCapabilitySaid").textContent({ timeout: 1_000 })
		.then((said) => said?.trim() ?? "", () => "");
}

/** Share the local session this browser keeps, from the Session tab, and
 * answer the link the new access is reached at. `answers` are the choices to
 * make instead of the card's own, which only observe. The link works while the
 * page has the workspace open, and again after a reload. */
export async function shareThroughSettings(page: Page, answers: readonly string[] = []): Promise<string> {
	await page.click("#settingsBtn");
	await page.click("#sessionTab");
	await page.click("#sessionShareOpen:not([disabled])");
	const card = page.locator(".session-issue-modal");
	for (const answer of answers) await card.getByText(answer, { exact: true }).click();
	await card.getByRole("button", { name: text.create, exact: true }).click();
	const field = card.getByRole("button", { name: text.copyAccess, exact: true });
	await field.waitFor({ timeout: 60_000 })
		.catch(async () => fail(`Share made no link: ${await card.innerText()}`));
	const link = (await field.locator(".copy-field-text").textContent())?.trim() ?? "";
	if (!link.startsWith("ocapn://")) fail(`Share showed something other than a link: ${link}`);
	await card.getByRole("button", { name: text.done, exact: true }).click();
	await card.waitFor({ state: "detached" });
	return link;
}

/** Move a browser onto the session a capability names. */
export async function attachThroughSettings(page: Page, capability: string, what: string): Promise<void> {
	await openAttachForm(page, capability);
	await Promise.all([
		page.waitForNavigation({ waitUntil: "domcontentloaded" }),
		page.click("#sessionAttachGo"),
	]).catch(async () =>
		fail(`${what} did not come back from attaching through Settings: ${await attachRefusal(page)}`)
	);
	await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
}

/** Paste a link the form refuses, and answer what it said. */
export async function attachRefused(page: Page, capability: string): Promise<string> {
	await openAttachForm(page, capability);
	await page.click("#sessionAttachGo");
	await page.waitForSelector("#sharedSessionCapabilitySaid", { timeout: 60_000 });
	return await attachRefusal(page);
}

/** Hand a browser the capability it is already holding, and prove nothing
 * happened.
 *
 * Its own act rather than the attach above with the navigation left out: what
 * this proves is an absence, and an absence has to be asserted rather than
 * awaited. The browser stays on the session it was already on, never opens a
 * second pair to that peer to find out, and does not reload. */
export async function reattachThroughSettings(page: Page, capability: string, what: string): Promise<void> {
	await openAttachForm(page, capability);
	const mark = await page.evaluate(() => {
		const marked = globalThis as unknown as { __attachMark?: number };
		marked.__attachMark = (marked.__attachMark ?? 0) + 1;
		return marked.__attachMark;
	});
	await page.click("#sessionAttachGo");
	// The field, not the button, says the attempt has settled: the field is
	// read-only exactly while the attempt runs, and the button stays disabled
	// after a success too, because a used capability empties the field.
	await page.waitForSelector("#sharedSessionCapability:not([disabled]):not([readonly])", { timeout: 60_000 })
		.catch(async () => fail(`${what} left the attach form working: ${await attachRefusal(page)}`));
	const refusal = await attachRefusal(page);
	if (refusal !== "") fail(`${what} was refused the capability it is already holding: ${refusal}`);
	const survived = await page.evaluate(() => (globalThis as unknown as { __attachMark?: number }).__attachMark);
	if (survived !== mark) {
		fail(`${what} reloaded over a capability that asked for no change`);
	}
	// A capability that has been used is not a pending change. Left in the field
	// it is one, and Settings stops the reader on the way out to ask about work
	// that is already done.
	if (await page.inputValue("#sharedSessionCapability") !== "") {
		fail(`${what} left the attach form still holding the capability it had already used`);
	}
	await page.locator(".session-attach-modal").getByRole("button", { name: "Close" }).click();
	await page.click("#settingsClose");
	await page.click("#settingsBtn");
	await page.click("#holdingsTab");
	if ((await page.textContent("#currentSessionCapability"))?.trim() !== capability) {
		fail(`${what} moved somewhere over its own capability`);
	}
	await page.click("#settingsClose");
}
