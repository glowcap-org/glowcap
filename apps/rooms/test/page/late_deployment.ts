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
/** The answer the page's host gives when it does not take a request. */
const HOST_REFUSED = "refresh the deployment plan first";

export async function lateDeployment(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	const refuse = (said = WHY) => page.evaluate((why) => notices.refuseActs(why), said);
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

	// A request the host refused is over, so the same repair can be asked again.
	await show({ late: "deployment" });
	await restore();
	await refuse(HOST_REFUSED);
	await page.locator("#late [role=alert]", { hasText: HOST_REFUSED }).waitFor()
		.catch((error) => fail(`the deployment page did not show the host's refusal: ${error}`));
	await restore();
	await refuse();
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

	// Back before the answer, the page shows it, so no notice repeats it.
	await show({ late: "deployment" });
	await restore();
	await page.click("#deploymentLeave");
	await page.click("#deploymentLeave");
	await refuse();
	await page.locator("#late [role=alert]", { hasText: WHY }).waitFor()
		.catch((error) => fail(`the deployment page did not show a refusal it came back to: ${error}`));
	if (await page.locator(".toast").count() > 0) fail("a refusal shown on return was also a notice");
	await show({ late: null });

	// The host verified the repair before its own call failed, so nothing says
	// that the repair did not go through.
	await show({ late: "deployment" });
	await restore();
	await page.click("#deploymentVerify");
	await page.getByText(copy.verified).waitFor();
	await page.click("#deploymentLeave");
	await refuse();
	await page.waitForTimeout(100);
	if (await page.locator(".toast").count() > 0) fail("a repair the host verified was announced as refused");
	await show({ late: null });
}
