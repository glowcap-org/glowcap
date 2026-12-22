// The deployment page's answers: a refusal stands on the page as a refusal,
// becomes a notice once the page has been left, and a fold keeps what it drew
// so it can close over it.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { pressRefused } from "../../lib/text/controls.ts";
import { deployment as copy } from "../../lib/text/deployment.ts";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

const WHY = "the route broke";

export async function lateDeployment(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	const refuse = () => page.evaluate((why) => notices.refuseActs(why), WHY);
	const restore = async () => {
		await page.getByRole("button", { name: copy.reviewFor(copy.review, "scout") }).click();
		await page.getByRole("button", { name: copy.restore, exact: true }).click();
		await page.getByText(copy.waiting).waitFor();
	};
	await show({ late: "deployment" });
	const saved = page.locator("#late details", { hasText: copy.rooms }).first();
	await saved.locator("summary").click();
	await saved.getByText("#desk").waitFor();
	await saved.locator("summary").click();
	// The fold hears that it closed a task after the click.
	await page.waitForTimeout(100);
	if (await saved.getByText("#desk").count() === 0) fail("a closing fold dropped what it was closing over");
	await restore();
	await refuse();
	await page.locator("#late [role=alert]", { hasText: WHY }).waitFor()
		.catch((error) => fail(`the deployment page did not show its refusal: ${error}`));
	if (await page.locator(".toast").count() > 0) fail("a refusal the deployment page shows was also a notice");
	await show({ late: null });

	await show({ late: "deployment" });
	await restore();
	await page.click("#deploymentLeave");
	await refuse();
	const said = pressRefused(copy.restore, WHY, "scout");
	await page.locator(".toast-text", { hasText: said }).waitFor()
		.catch((error) => fail(`a refusal after the deployment page was left was not said: ${error}`));
	// The host may still act on it, so the page holds the request on return.
	await page.click("#deploymentLeave");
	await page.locator("#late [role=alert]", { hasText: WHY }).waitFor()
		.catch((error) => fail(`the deployment page forgot a request it still waits on: ${error}`));
	await show({ late: null });
	await page.mouse.move(1200, 700);
	await gone();
}
