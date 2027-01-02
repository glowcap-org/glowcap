// An operator ticks rooms and forgets them together. A tick belongs to the row
// it was put on, a list is narrowed by the directory and not by its first page,
// and the question is about the rooms as the directory has them when it is asked.
import type { Page } from "playwright";
import {
	operatorChoiceDropped,
	operatorChoiceMembers,
	operatorFilterOccupied,
	operatorForgetRetiring,
	sweepStop,
} from "../../lib/text/operator.ts";
import { tickRow, ticksChosen } from "../../lib/text/ticks.ts";
import { fail } from "../support/fail.ts";
import type { NoticesPage } from "./notices_fixture.tsx";
import type { ChoosingPage } from "./operator_choice.tsx";

declare const notices: NoticesPage;
declare const choosing: ChoosingPage;

export async function operatorChoosing(
	page: Page,
	show: (patch: Parameters<NoticesPage["show"]>[0]) => Promise<void>,
) {
	const land = () => page.evaluate(() => notices.landActs());
	const refuse = (why: string) => page.evaluate((why) => notices.refuseActs(why), why);
	const late = page.locator("#late");
	/** Change the directory, and wait for the page to draw it. */
	const hold = (names: string[], joined: string[] = [], version = "1") =>
		page.evaluate(async ([names, joined, version]) => {
			choosing.hold(names, joined, version);
			await new Promise((next) => requestAnimationFrame(() => setTimeout(next)));
		}, [names, joined, version] as const);
	const tick = (name: string) => late.getByRole("checkbox", { name: tickRow(name), exact: true });
	const all = page.locator("#operatorChoiceAll-stewardships");
	const ask = page.locator("#operatorChoiceAsk-stewardships");
	const go = page.locator("#operatorChoiceGo-stewardships");
	const focused = () => page.evaluate(() => document.activeElement?.id || document.activeElement?.textContent || "");

	await show({ late: "choice" });
	await hold(["ash", "elm"]);
	await tick("ash").check();
	await hold(["ash", "elm"], [], "2");
	if (await tick("ash").isChecked()) fail("a replacement room inherited the old room’s tick");
	await tick("ash").check();
	await hold(["elm", "fir"], [], "2");
	await hold(["ash", "elm"], [], "2");
	if (await tick("ash").isChecked()) fail("a room that came back by an old name came back ticked");

	// A press on rooms that changed says why nothing is asked.
	await tick("ash").check();
	await ask.click();
	await hold(["ash", "elm"], [], "3");
	await land();
	await late.getByText(operatorChoiceDropped, { exact: true }).waitFor()
		.catch(() => fail("a ticked room changed as it was asked about, and nothing said so"));
	if (await go.count() !== 0) fail("a question was asked about a room that is no longer ticked");
	await hold(["ash", "elm"]);

	// Select all reads the rooms past the page before it ticks any.
	await hold(["ash", "elm", "fir", "oak"], ["elm"]);
	const stop = late.getByRole("button", { name: sweepStop, exact: true });
	await all.click();
	if (!await tick("ash").isDisabled()) fail("Select all still accepted changes it would overwrite");
	await stop.click();
	if (await focused() !== "operatorChoiceAll-stewardships") fail(`Stop left the focus on "${await focused()}"`);
	await land();
	if (await late.locator(".tick input:checked").count() !== 0) fail("Select all ticked its rows after Stop");

	// When the rest cannot be read, the next press clears what is ticked.
	await tick("ash").check();
	await all.click();
	await refuse("The directory is busy.");
	await late.getByText("The directory is busy.").waitFor();
	if (!await tick("ash").isChecked()) fail("a refused Select all took a tick with it");
	await all.click();
	if (await tick("ash").isChecked()) fail("the box could not clear once the rest was refused");

	// A room's name ticks it, and the box over some ticked rooms ticks the rest.
	// Over all of them it takes the ticks away.
	await late.getByText("ash", { exact: true }).click();
	if (!await tick("ash").isChecked()) fail("pressing a room's name did not tick it");
	if (!await all.evaluate((box: HTMLInputElement) => box.indeterminate)) fail("one ticked room of four read as all");
	await all.click();
	await land();
	await late.getByText(ticksChosen(4), { exact: true }).waitFor()
		.catch(() => fail("the box over some ticked rooms did not tick the rest"));
	await all.click();
	if (await late.locator(".tick input:checked").count() !== 0) {
		fail("the box over every ticked room left one ticked");
	}

	// Hiding the rooms with members is one read, which the directory answers for
	// every room it holds. A refused one leaves the list as it was.
	const heading = page.locator("#choosingFilter");
	const occupied = page.locator("#choosingFilterPanel").getByRole("checkbox", {
		name: operatorFilterOccupied,
		exact: true,
	});
	await tick("elm").check();
	await heading.click();
	await occupied.uncheck();
	const wait = page.locator("#choosingFilterPanel .filter-choice", { hasText: operatorFilterOccupied })
		.locator(".filter-wait");
	await wait.waitFor({ state: "attached" }).catch(() =>
		fail("a filter being read said nothing on the answer that was pressed")
	);
	// This fixture normally tests controls without the page stylesheet.
	// The fade and the spin need separate boxes or one replaces the other.
	const filterSheet = await page.addStyleTag({ url: "/page.css" });
	const ring = await wait.evaluate((node) => {
		const style = getComputedStyle(node, "::before");
		return style.animationName === "turn" && parseFloat(style.width) > 0;
	});
	await filterSheet.evaluate((node) => (node as Element).remove());
	if (!ring) fail("the filter wait did not spin while the directory read was pending");
	if (await heading.locator(".list-filter-count").count() !== 0) {
		fail("the heading counted rooms for a filter before the directory answered it");
	}
	await refuse("The directory is busy.");
	await late.getByRole("alert").getByText("The directory is busy.").waitFor()
		.catch(() => fail("a filter the directory refused did not say why"));
	if (!await page.locator("#choosingFilterPanel .filter-refused").isVisible()) {
		fail("the open filter covered the reason the directory gave");
	}
	await wait.waitFor({ state: "detached" })
		.catch(() => fail("a refused filter went on saying that it was being read"));
	if (!await occupied.isChecked()) fail("a refused filter stayed set over a list it does not narrow");
	if (!await tick("elm").isChecked()) fail("a refused filter took a tick with it");
	await occupied.uncheck();
	// Tab past the last answer goes on from the heading, into the list.
	await page.locator("#choosingFilterClear").press("Tab");
	if (await page.locator("#choosingFilterPanel").count() !== 0) fail("Tab past the last answer left the filter open");
	if (!await page.evaluate(() => document.activeElement?.closest("#choosing"))) {
		fail(`Tab past the last answer left the list for "${await focused()}"`);
	}
	await land();
	await heading.getByText("3", { exact: true }).waitFor()
		.catch(() => fail("the heading did not count the rooms the filter leaves"));
	await tick("fir").waitFor().catch(() => fail("a narrowed list kept its first page as it was"));
	if (await tick("elm").count() !== 0) fail("the rooms with members stayed on the page");
	if (await late.locator(".tick input:checked").count() !== 0) fail("a hidden row kept its tick");
	await all.click();
	await land();
	await late.getByText(ticksChosen(3), { exact: true }).waitFor()
		.catch(() => fail("Select all did not tick every room the filter leaves"));

	// A room somebody joins is no longer one the reader asked for.
	await hold(["ash", "elm", "fir", "oak"], ["elm", "oak"]);
	await late.getByText(ticksChosen(2), { exact: true }).waitFor()
		.catch(() => fail("a room somebody joined stayed ticked among the empty ones"));
	// The filter hides every room now, and showing them again keeps its panel.
	const everyone = ["ash", "elm", "fir", "oak"];
	await hold(everyone, everyone);
	await heading.click();
	await page.click("#choosingFilterClear");
	if (await page.locator("#choosingFilterPanel").count() === 0) {
		fail("showing every room closed the filter before its reader was done with it");
	}
	await page.keyboard.press("Escape");
	await land();
	await hold(["ash", "elm", "fir", "oak"], ["elm"]);
	await all.click();
	await land();
	await late.getByText(ticksChosen(4), { exact: true }).waitFor()
		.catch(() => fail("Select all did not tick every room"));
	await tick("elm").uncheck();

	// Somebody joins while the rows stand still.
	await ask.click();
	await hold(["ash", "elm", "fir", "oak"], ["elm", "oak"]);
	await land();
	await go.waitFor().catch(() => fail("the rooms were read again and nothing was asked"));
	await late.getByText(operatorChoiceMembers(1, 3)).waitFor()
		.catch(() => fail("the question did not say that somebody had joined one of the rooms"));
	await tick("fir").uncheck();
	await go.waitFor({ state: "detached" }).catch(() => fail("a question outlived the rooms it was asked about"));

	// Forgetting every room takes the list, and the answer takes the focus.
	await all.click();
	await late.getByText(ticksChosen(4), { exact: true }).waitFor();
	await ask.click();
	await land();
	await go.waitFor();
	// Somebody joins ash after the question said that it was empty, so what is
	// sent still says so and the directory can keep it.
	await hold(["ash", "elm", "fir", "oak"], ["ash", "elm", "oak"]);
	await go.press("Enter");
	const answer = operatorForgetRetiring.done(4);
	await page.waitForFunction((answer) => {
		notices.landActs();
		return document.getElementById("late")?.textContent?.includes(answer);
	}, answer).catch(() => fail(`the page did not say "${answer}"`));
	const sent = JSON.stringify(await page.evaluate(() => choosing.sent()));
	const asked = JSON.stringify([["ash", "1", "empty"], ["elm", "1"], ["fir", "1", "empty"], ["oak", "1"]]);
	if (sent !== asked) fail(`forgetting the rooms sent ${sent}, not what was asked about: ${asked}`);
	await late.locator("li").first().waitFor({ state: "detached" });
	if (await focused() !== answer) fail(`forgetting every room left the focus on "${await focused()}"`);

	// The head of a long list stays in reach with nothing ticked, over its rows.
	const sheet = await page.addStyleTag({ url: "/ticks.css" });
	await hold(Array.from({ length: 80 }, (_, at) => `room-${at}`));
	await tick("room-79").scrollIntoViewIfNeeded();
	await page.waitForFunction(() => document.querySelector("#late .tick-bar")?.hasAttribute("data-stuck"))
		.catch(() => fail("a list's head did not mark that rows pass under it"));
	const reached = await all.evaluate((box) => {
		const { x, y, width, height } = box.getBoundingClientRect();
		return document.elementFromPoint(x + width / 2, y + height / 2) === box;
	});
	if (!reached) fail("the head of a list left with its first rows");
	const slid = await tick("room-79").evaluate(async (box) => {
		(box as HTMLInputElement).click();
		await new Promise(requestAnimationFrame);
		const head = document.querySelector("#late .tick-bar");
		return head?.getAnimations().some(({ effect }) =>
			(effect as KeyframeEffect).getKeyframes().some((frame) => frame.transform != null)
		);
	});
	if (slid !== false) fail("ticking a row far down a list slid its head");
	await sheet.evaluate((link) => (link as Element).remove());
	await show({ late: null });
}
