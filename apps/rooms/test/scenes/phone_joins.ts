// A join refused where the list covers the card that asked, and one that opens
// while another is refused.
import type { Browser } from "playwright";
import type { PhonePage } from "./phone_join_fixture.tsx";
import { dismissJoinRefusal, refusedRoomLink, roomRefused } from "../../lib/text/admission.ts";
import { joinCreateRoom, joinCreating, joinTitleCreate, joinTitleJoinOrWatch } from "../../lib/text/join.ts";
import { rowLeave } from "../../lib/text/conversation.ts";
import { refusalText } from "../../lib/text/failure.ts";
import { RoomsError } from "../../lib/error_codes.ts";
import { fail } from "../support/fail.ts";

declare const phone: PhonePage;

/** `url` serves the phone fixture. What a page throws is added to `errors`. */
export async function phoneJoins(browser: Browser, url: string, errors: string[]): Promise<void> {
	// On a phone the list covers the card that asks, so the list or a notice
	// answers. A room holding a line not sent asks on its card before it is left.
	for (const kind of ["wait", "broken"]) {
		const small = await browser.newPage({ viewport: { width: 390, height: 800 } });
		small.setDefaultTimeout(10_000);
		small.on("pageerror", (error) => errors.push(String(error)));
		await small.goto(`${url}?kind=${kind}`);
		await small.click("#newRoomBtn").catch((error) => fail(`the phone page: ${errors.join("; ") || error}`));
		await small.keyboard.type("plans");
		await small.keyboard.press("Enter");
		const answer = kind === "wait" ? small.locator("#rail .join-refusal-row") : small.locator(".toast-text", {
			hasText: roomRefused("plans", "").trim(),
		});
		await answer.waitFor().catch(async () =>
			fail(`a refused join (${kind}) said nothing over the list: ${await small.locator("body").innerText()}`)
		);
		if (kind === "wait" && await small.locator(".toast-text").count() > 0) {
			fail("the list and a notice both said it");
		}
		// The wait covers the whole directory, so another room asked for under
		// the list is told of it too, and again once that was put away.
		if (kind === "wait") {
			for (const room of ["other", "other"]) {
				await small.fill("#newRoomInput", room);
				await small.press("#newRoomInput", "Enter");
				const told = small.getByRole("button", { name: dismissJoinRefusal(room) });
				await told.waitFor().catch(() => fail(`a join of ${room} met the wait and nothing said so`));
				await told.click();
				await told.waitFor({ state: "detached" });
			}
			const joins = await small.evaluate(() => phone.joins);
			if (joins !== 1) fail(`a wait let ${joins} joins through`);
		}
		await small.getByRole("button", { name: rowLeave("#lobby", "", false) }).first().click({ force: true });
		await small.waitForFunction(() => phone.asked.length > 0);
		const asked = await small.evaluate(() => phone.asked.join());
		if (asked !== "about true") fail(`leaving a room with a line not sent asked for ${asked}`);
		await small.close();
	}
	// A pasted link is not called by the room the field remembers.
	const pasted = await browser.newPage({ viewport: { width: 390, height: 800 } });
	pasted.setDefaultTimeout(10_000);
	pasted.on("pageerror", (error) => errors.push(String(error)));
	await pasted.goto(`${url}?kind=link`);
	await pasted.fill("#joinAddressField", "ocapn://127.0.0.1%3A1234.tcp/s/ZXhhY3Qtcm9vbQ");
	if (await pasted.inputValue("#joinForm input[name=room]") !== "lobby-before") {
		fail("the card does not offer the room joined before");
	}
	await pasted.click("#joinBtn");
	await pasted.waitForFunction(() => phone.joins === 1);
	await pasted.evaluate(() => phone.refuseLink());
	const unnamed = await pasted.locator(".toast-text").innerText()
		.catch(() => fail("a refused link said nothing over the list"));
	if (!unnamed.includes(roomRefused(refusedRoomLink, "").trim())) fail(`a refused link was called: ${unnamed}`);
	await pasted.close();
	// The sidebar's field stays live while the card joins. Naming another room
	// there leaves the refusal of the first nowhere on the card to stand.
	for (const moved of [false, true]) {
		const wide = await browser.newPage();
		wide.setDefaultTimeout(10_000);
		wide.on("pageerror", (error) => errors.push(String(error)));
		await wide.goto(`${url}?kind=moving`);
		await wide.click("#newRoomBtn");
		await wide.fill("#newRoomInput", "plans");
		await wide.press("#newRoomInput", "Enter");
		await wide.waitForFunction(() => phone.joins === 1);
		if (moved) await wide.fill("#newRoomInput", "plansx");
		await wide.evaluate(() => phone.refuseLink());
		const said = moved
			? wide.locator(".toast-text", { hasText: roomRefused("plans", "").trim() })
			: wide.locator("#joinError");
		await said.waitFor().catch(() =>
			fail(`a join refused with its room ${moved ? "changed" : "kept"} said nothing`)
		);
		if (!moved && await wide.locator(".toast-text").count() > 0) fail("the card and a notice both said a refusal");
		await wide.close();
	}
	// A wait met from the card bars its button, which keeps the keyboard.
	const card = await browser.newPage();
	card.setDefaultTimeout(10_000);
	card.on("pageerror", (error) => errors.push(String(error)));
	await card.goto(`${url}?kind=card`);
	await card.fill("#joinForm input[name=room]", "plans");
	for (const press of ["#joinBtn", "#joinBtn", "#joinForm input[name=room]"]) {
		await card.focus(press);
		await card.keyboard.press("Enter");
		await card.locator(`#joinForm:has(.join-fields:not([inert])) #joinBtn[aria-disabled="true"]`).waitFor()
			.catch(() => fail("a join the card made did not show its wait"));
		if (await card.evaluate((at) => !document.activeElement?.matches(at), press)) {
			fail(`a wait took the keyboard off ${press}`);
		}
	}
	const sent = await card.evaluate(() => phone.sent);
	if (sent !== 1) fail(`the card asked ${sent} times over one wait`);
	// With the keyboard taking most of the screen the card has more below.
	// Its edge must clear at the end and disappear when the card fits again.
	await card.addStyleTag({ url: "/page.css" });
	await card.evaluate(() => {
		const region = document.querySelector<HTMLElement>("#work")!;
		region.classList.add("log-scroll");
		region.style.height = "100dvh";
	});
	const edge = (position: "start" | "end" | "fits") =>
		card.waitForFunction((position) => {
			const body = document.querySelector(".join-wrap")!;
			const opacity = Number(getComputedStyle(body.parentElement!, "::after").opacity);
			const more = body.scrollHeight - body.clientHeight;
			if (position === "fits") return more === 0 && opacity === 0;
			if (more <= 32) return false;
			// The refusal can still be expanding while the viewport changes.
			body.scrollTop = position === "start" ? 0 : more;
			return position === "start" ? opacity > .9 : opacity < .01;
		}, position);
	await card.setViewportSize({ width: 390, height: 300 });
	await edge("start");
	await edge("end");
	await edge("start");
	await card.setViewportSize({ width: 390, height: 1200 });
	await edge("fits");
	await card.close();
	// A server too busy to say when says so on the address, since there is no
	// wait to count down.
	const busy = await browser.newPage();
	busy.setDefaultTimeout(10_000);
	busy.on("pageerror", (error) => errors.push(String(error)));
	await busy.goto(`${url}?kind=busy`);
	await busy.locator("#joinAddressField").fill("127.0.0.1:9999")
		.catch((error) => fail(`the join card: ${errors.join("; ") || error}`));
	await busy.click("#joinBtn");
	await busy.locator("#joinForm [role=alert]", { hasText: refusalText(new RoomsError("admission-busy", "")) })
		.waitFor().catch(async () => fail(`a busy server said nothing: ${await busy.locator("body").innerText()}`));
	await busy.close();
	// A room that opens says nothing of the wait another room met meanwhile.
	const desk = await browser.newPage();
	desk.setDefaultTimeout(10_000);
	desk.on("pageerror", (error) => errors.push(String(error)));
	await desk.goto(`${url}?kind=lands`);
	const name = desk.locator("#joinForm input[name=room]");
	await name.waitFor().catch((error) => fail(`the join card: ${errors.join("; ") || error}`));
	const title = desk.locator("#joinForm h2");
	// A name typed letter by letter is no room until it is whole, and the title waits for that.
	await desk.evaluate(() => phone.list("annex"));
	await title.evaluate((heading) =>
		new MutationObserver(() => heading.dataset.said = `${heading.dataset.said ?? ""}|${heading.textContent}`)
			.observe(heading, { characterData: true, childList: true, subtree: true })
	);
	await name.pressSequentially("annex", { delay: 20 });
	await desk.waitForTimeout(600);
	const flashed = await title.getAttribute("data-said");
	if (flashed !== `|${joinTitleJoinOrWatch}`) {
		fail(`typing the name of a listed room did not change the title once: ${flashed}`);
	}
	await name.fill("plans");
	const button = desk.locator("#joinBtn");
	await button.filter({ hasText: joinCreateRoom }).waitFor();
	if (await title.textContent() !== joinTitleJoinOrWatch) fail("the title did not wait for the name to be whole");
	await title.filter({ hasText: joinTitleCreate }).waitFor();
	await name.press("Enter");
	await desk.evaluate(() => document.querySelector<HTMLFormElement>("#joinForm")?.requestSubmit());
	await desk.locator("#joinForm .join-fields[inert]").waitFor();
	// The directory lists the new room before the card hears that it was made.
	await button.filter({ hasText: joinCreating }).waitFor();
	await desk.evaluate(() => phone.list("plans"));
	await desk.waitForTimeout(600);
	const making = `${await title.textContent()} ${await button.textContent()}`;
	if (!making.includes(joinTitleCreate) || !making.includes(joinCreating)) {
		fail(`a room being made was called something else once listed: ${making}`);
	}
	await desk.evaluate(() => phone.land());
	await desk.locator("#joinForm").waitFor({ state: "detached" });
	await desk.evaluate(() => new Promise((drawn) => requestAnimationFrame(() => setTimeout(drawn))));
	const joins = await desk.evaluate(() => phone.joins);
	if (joins !== 1) fail(`pressing Enter twice asked for ${joins} rooms`);
	const blamed = await desk.locator(".toast-text").allInnerTexts();
	if (blamed.length > 0) fail(`a room that opened was called refused: ${JSON.stringify(blamed)}`);
	await desk.close();
}
