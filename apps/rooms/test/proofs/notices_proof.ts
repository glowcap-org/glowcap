// The shipped notice components in a real browser, where their effects and
// timers run. A refusal whose control has gone is raised as a notice, one still
// on screen is not, and a notice keeps its time while its tab is hidden.
import { type Browser, chromium } from "playwright";
import type { NoticesPage } from "../page/notices_fixture.tsx";
import { dismissJoinRefusal, retryJoin } from "../../lib/text/admission.ts";
import {
	archiveHistoryTitle,
	archiveShareWith,
	historyShareRefused,
	invitationDeclineRefused,
	invitationTakeRefused,
	leaveRefused,
	roomAccessRefused,
	standingAway,
	standingRefused,
} from "../../lib/text/controls.ts";
import { archiveDoorOpen } from "../../lib/text/archive.ts";
import { rowDeclineInvitation, rowLeave, rowTakeInvitation } from "../../lib/text/conversation.ts";
import { fail } from "../support/fail.ts";
import { ROOT } from "../support/paths.ts";

declare const notices: NoticesPage;

const deadline = setTimeout(() => fail("notices proof timed out after 60s"), 60_000);
const out = await Deno.makeTempDir({ prefix: "rooms-notices-" });
let browser: Browser | null = null;
let front: Deno.HttpServer | null = null;
try {
	const built = await new Deno.Command(Deno.execPath(), {
		args: [
			"bundle",
			`--config=${ROOT}apps/rooms/deno.json`,
			"--platform=browser",
			`--output=${out}/page.js`,
			`${ROOT}apps/rooms/test/page/notices_fixture.tsx`,
		],
		stdout: "piped",
		stderr: "piped",
	}).output();
	if (!built.success) fail(new TextDecoder().decode(built.stderr));
	const script = await Deno.readFile(`${out}/page.js`);
	front = Deno.serve(
		{ port: 0, hostname: "127.0.0.1", onListen() {} },
		(request) =>
			new URL(request.url).pathname === "/page.js"
				? new Response(script, { headers: { "content-type": "text/javascript" } })
				: new Response('<!doctype html><div id="app"></div><script type="module" src="/page.js"></script>', {
					headers: { "content-type": "text/html" },
				}),
	);
	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const page = await browser.newPage();
	page.setDefaultTimeout(10_000);
	const errors: string[] = [];
	page.on("pageerror", (error) => errors.push(String(error)));
	await page.clock.install();
	await page.goto(`http://127.0.0.1:${(front.addr as Deno.NetAddr).port}/`);
	await page.waitForSelector("#act").catch((error) => fail(`the page did not draw: ${errors.join("; ") || error}`));
	const texts = () => page.locator(".toast-text").allInnerTexts();
	const raised = (text: string) =>
		page.locator(".toast-text", { hasText: text }).waitFor().catch(async () =>
			fail(`no notice says ${JSON.stringify(text)}, only ${JSON.stringify(await texts())}; ${errors.join("; ")}`)
		);

	await page.evaluate(() => notices.answer("while shown"));
	await page.click("#act");
	await page.evaluate(() => notices.settle("while shown"));
	await page.waitForFunction(() => document.querySelector("#act") != null);
	await page.evaluate(() => notices.surface("closed"));
	await page.evaluate(() => notices.answer("once closed"));
	await raised("Late answer: once closed");
	await page.click("#act");
	await page.evaluate(() => notices.surface("gone"));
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
	await hide(true);
	await page.evaluate(() => notices.raise("Raised behind another tab."));
	await raised("Raised behind another tab.");
	await minutePasses();
	if ((await texts()).length !== 1) fail("a notice ran out while its tab was hidden");
	await hide(false);
	await gone();

	// The sidebar's own rows: each answer lands after its row has gone.
	const answers = [
		[rowTakeInvitation("bo", "den", ""), invitationTakeRefused],
		[rowDeclineInvitation("bo", "den", ""), invitationDeclineRefused],
	] as const;
	for (const [control, refused] of answers) {
		await page.evaluate(() => notices.rows(true));
		await page.getByRole("button", { name: rowLeave("#lobby", "", false) }).click();
		await page.getByRole("button", { name: control }).click();
		await page.evaluate(() => notices.rows(false));
		await page.mouse.move(1200, 700);
		await page.evaluate(() => notices.refuseRows("the route broke"));
		await raised(refused("den", "the route broke"));
		await raised(leaveRefused("#lobby", "").trim());
		await gone();
	}
	// A room card's own acts, answered after the card has gone.
	await page.evaluate(() => notices.acts(true));
	await page.click("#access");
	await page.locator(".standing-said").click();
	await page.getByText(standingAway, { exact: true }).click();
	await page.getByRole("button", { name: archiveDoorOpen }).click();
	await page.getByRole("dialog", { name: archiveHistoryTitle }).waitFor();
	await page.getByLabel(archiveShareWith).fill("bo");
	await page.getByLabel(archiveShareWith).press("Enter");
	await page.evaluate(() => notices.acts(false));
	await page.mouse.move(1200, 700);
	await page.evaluate(() => notices.refuseActs("the route broke"));
	for (
		const refused of [
			roomAccessRefused("lobby", "the route broke"),
			standingRefused("#lobby", "").trim(),
			historyShareRefused("bo", "the route broke"),
		]
	) await raised(refused);
	await gone();
	await page.evaluate(() => notices.refuseOps("the old link was refused"));
	await page.locator(".ops-head", { hasText: "the old link was refused" }).waitFor();

	// Operations is left only for a room that opened, and dismissing is final.
	await page.evaluate(() => notices.keepJoin());
	const row = page.locator(".join-refusal-row");
	for (const [opened, shows] of [[false, 0], [true, 1]] as const) {
		await row.getByRole("button", { name: retryJoin }).click();
		await page.evaluate((opened) => notices.retried(opened), opened);
		await page.waitForFunction(() => document.querySelector(".join-refusal-row [aria-busy=true]") == null);
		const seen = await page.evaluate(() => notices.shows);
		if (seen !== shows) fail(`a retry that ${opened ? "opened" : "failed"} left Operations ${seen} times`);
	}
	await row.getByRole("button", { name: dismissJoinRefusal("plans") }).click();
	await row.waitFor({ state: "detached" });
	if (errors.length !== 0) fail(`the page threw: ${errors.join("; ")}`);
	console.log("PASS: late refusals become notices, hidden notices wait, and a refused join retries and dismisses");
} finally {
	clearTimeout(deadline);
	await browser?.close();
	await front?.shutdown();
	await Deno.remove(out, { recursive: true });
}
