// Reads a person asked for that were refused. Each says why with its own way
// to ask again, and one that then answers takes the reason away. A sweep whose
// page was left says in a notice how far it got.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { operatorCountsMatching, referencesSweepSubject, sweepLeft, sweepRefused } from "../../lib/text/ops.ts";
import { partTryAgain } from "../../lib/text/page.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

const WHY = "the route broke";

export async function refusedReads(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
): Promise<void> {
	const refuse = () => page.evaluate((why) => notices.refuseActs(why), WHY);
	const land = () => page.evaluate(() => notices.landActs());
	const why = page.locator("#late [role=alert]", { hasText: WHY });
	const again = page.locator("#late").getByRole("button", { name: partTryAgain });
	const field = page.locator("#operatorSearch");
	const searching = page.locator("#operatorSearchSaid", { hasText: "Searching" });
	await show({ late: "search" });
	await field.fill("alice");
	await searching.waitFor();
	await refuse();
	await why.waitFor().catch(() => fail("a refused search did not say why"));
	await field.press("Enter");
	await searching.waitFor().catch(() => fail("Enter did not ask a refused search again"));
	await refuse();
	await why.waitFor();
	await again.click();
	await searching.waitFor().catch(() => fail("Try again did not ask a refused search again"));
	if (!await field.evaluate((at) => at === document.activeElement)) fail("asking again dropped the keyboard");
	await land();
	await page.locator("#operatorSearchSaid", { hasText: operatorCountsMatching("alice") }).waitFor()
		.catch(() => fail("a search asked again did not search for what the field says"));
	if (await why.count() > 0) fail("a search that answered kept its old refusal");
	await show({ late: null });

	await show({ late: "bridgeRead" });
	await refuse();
	await why.waitFor().catch(() => fail("an identity form that could not be read did not say why"));
	await again.click();
	await land();
	await page.locator("#late").getByText("Your libera identity").first().waitFor()
		.catch(() => fail("Try again did not read the identity form"));
	if (await why.count() > 0) fail("an identity form that was read kept its old refusal");
	// Read again as the seat moves, a form already drawn stays and says the same.
	await page.click("#seatMoves");
	await refuse();
	await again.click().catch(() => fail("a form that could not be read again offered no way to ask"));
	if (await page.locator("#late").getByText("Your libera identity").count() === 0) {
		fail("a refused read took the form");
	}
	await land();
	await why.waitFor({ state: "detached" }).catch(() => fail("a form read again kept its refusal"));
	await show({ late: null });

	// A sweep stops when its page is left, with rows still to go or refused.
	for (const refused of [true, false]) {
		await show({ late: "sweep" });
		await page.click("#operatorSweepAsk-references");
		await page.click("#operatorSweepGo-references");
		await show({ late: null });
		await (refused ? refuse() : land());
		const said = refused
			? sweepRefused(WHY, "Released", 0, referencesSweepSubject)
			: sweepLeft("Released", 100, referencesSweepSubject, 500);
		await page.locator(".toast-text", { hasText: said }).waitFor()
			.catch(() => fail(`a sweep whose page was left did not say "${said}"`));
	}
}
