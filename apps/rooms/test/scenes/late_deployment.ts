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
const HOST_REFUSED = "The deployment changed before this was sent. Check the latest report.";

export async function lateDeployment(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
	gone: () => Promise<void>,
) {
	const refuse = (said = WHY) => page.evaluate((why) => notices.refuseActs(why), said);
	const restore = async () => {
		await page.getByRole("button", { name: copy.reviewFor(copy.review, "scout") }).click();
		await page.getByRole("button", { name: copy.approve, exact: true }).click();
		await page.getByText(copy.waiting).waitFor();
	};
	await show({ late: "deployment" });
	const saved = page.locator("#late #deployment-rooms details").first();
	await saved.locator("summary").click();
	await saved.getByText(copy.members, { exact: true }).waitFor();
	await saved.locator("summary").click();
	// The fold hears that it closed a task after the click.
	await page.waitForTimeout(100);
	if (await saved.getByText(copy.members, { exact: true }).count() === 0) {
		fail("a closing fold dropped what it was closing over");
	}
	await restore();
	await refuse();
	// Said beside the change it is about, with the reader's place kept there.
	const beside = page.locator("#deploymentChanges .entry", { hasText: "scout" }).locator(".deployment-answers:focus");
	await beside.locator("[role=alert]", { hasText: WHY }).waitFor()
		.catch((error) => fail(`the deployment page did not show its refusal beside the change: ${error}`));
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
	const said = pressRefused(copy.approve, WHY, "scout");
	await page.locator(".toast-text", { hasText: said }).waitFor()
		.catch((error) => fail(`a refusal after the deployment page was left was not said: ${error}`));
	// The host may still act on it, so the page holds the request on return.
	await page.click("#deploymentLeave");
	await page.locator("#late [role=alert]", { hasText: WHY }).waitFor()
		.catch((error) => fail(`the deployment page forgot a request it still waits on: ${error}`));
	await show({ late: null });
	await page.mouse.move(1200, 700);
	await gone();

	// A phone's rooms list covers the page without leaving it.
	await show({ late: "deployment" });
	await restore();
	await page.click("#deploymentCover");
	await refuse();
	await page.locator(".toast-text", { hasText: said }).waitFor()
		.catch((error) => fail(`a refusal under the rooms list was not said: ${error}`));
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
	// A review outlasts one read that failed, and a while in another tab. The
	// report did not stop, so nothing says that it did.
	const commit = page.getByRole("button", { name: copy.approve, exact: true });
	const stands = async (what: string) => {
		if (!await commit.isVisible()) fail(`${what} closed the review`);
		if (await page.getByText(copy.interrupted).count() > 0) fail(`${what} was called a stopped report`);
		if (await page.getByText(copy.notUpdating).count() > 0) fail(`${what} was tagged as not updating`);
	};
	await show({ late: "deployment" });
	await page.getByRole("button", { name: copy.reviewFor(copy.review, "scout") }).click();
	await page.click("#deploymentFail");
	await page.getByText(copy.lost).waitFor().catch((error) => fail(`a failed read was not said: ${error}`));
	await stands("one failed read");
	await page.click("#deploymentFail");
	await page.getByText(copy.lost).waitFor({ state: "detached" });
	await page.evaluate(() => {
		const now = Date.now;
		const turn = (hidden: boolean) => {
			Object.defineProperty(document, "hidden", { configurable: true, value: hidden });
			document.dispatchEvent(new Event("visibilitychange"));
		};
		turn(true);
		return new Promise<void>((done) =>
			setTimeout(() => {
				Date.now = () => now() + 95_000;
				turn(false);
				setTimeout(() => {
					Date.now = now;
					Reflect.deleteProperty(document, "hidden");
					done();
				}, 300);
			}, 100)
		);
	});
	await stands("a while in another tab");
	await show({ late: null });

	await show({ late: "deployment" });
	await restore();
	await page.click("#deploymentVerify");
	await page.getByText(copy.verified).waitFor();
	// The reader had gone on to another control, so the answer leaves them there.
	if (await page.locator("#deploymentVerify:focus").count() === 0) fail("a verified repair took the reader's place");
	await page.click("#deploymentLeave");
	await refuse();
	await page.waitForTimeout(100);
	if (await page.locator(".toast").count() > 0) fail("a repair the host verified was announced as refused");
	await show({ late: null });

	// Replacing the operator link ends its pending request in this view.
	await show({ late: "deployment" });
	await restore();
	await page.click("#deploymentLook");
	await refuse();
	await page.waitForTimeout(100);
	if (await page.locator(".toast").count() > 0) fail("a previous operator link announced a late refusal");
	await page.click("#deploymentLook");
	await page.getByRole("button", { name: copy.reviewFor(copy.review, "scout") }).waitFor();
	await show({ late: null });

	// A diagnostics link reads the same page, before and after an approval, with
	// nothing on it that would act.
	const acts = page.locator("#late .deployment").getByRole("button", {
		name: new RegExp(`${copy.review}|${copy.approve}|${copy.withdraw}`),
	});
	const readsOnly = async (shown: string) => {
		await page.getByText(shown).waitFor().catch((error) => fail(`the page shows no "${shown}": ${error}`));
		await acts.first().waitFor();
		await page.click("#deploymentLook");
		await acts.first().waitFor({ state: "detached" })
			.catch((error) => fail(`a diagnostics link was offered a way to act: ${error}`));
		await page.getByText(shown).waitFor();
	};
	await show({ late: "deployment" });
	await readsOnly(copy.changes);
	await page.getByText(copy.lookOnly).waitFor();
	await page.click("#deploymentLook");
	await page.getByText(copy.lookOnly).waitFor({ state: "detached" });
	await page.click("#deploymentApprove");
	await readsOnly(copy.approved);
	await show({ late: null });
}
