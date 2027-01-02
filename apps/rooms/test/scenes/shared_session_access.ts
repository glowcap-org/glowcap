// The production editor issues use separately from management, and lifecycle
// changes reach a view already holding the exact issued endpoint.
import type { Browser, Locator, Page } from "playwright";
import { Buffer } from "node:buffer";
import { accessText as text } from "../../lib/text/access.ts";
import { LOCAL_REFUSALS } from "../../lib/text/local_refusals.ts";
import { openSessionSettings, sessionAccessNext } from "../../lib/text/page.ts";
import { sessionNotices } from "../../lib/text/session_notices.ts";
import { fail } from "../support/fail.ts";
import { confirmRoomDeletion, openLineMenu, say, waitForPostedLine } from "./harness.ts";
import { png } from "./png.ts";
import { namedRoomRow } from "../support/conversation_row.ts";

// Watch the actual exit, including the interval after dialog.close() while
// the card is fading. A hidden card can still be connected during that time.
async function closeCard(content: Locator, close: () => Promise<void>) {
	const stayed = await content.evaluateHandle((node) => {
		const dialog = node.closest("dialog")!;
		const result = new Promise<boolean>((resolve) => {
			function frame() {
				if (!dialog.isConnected) return resolve(true);
				if (!node.isConnected) return resolve(false);
				requestAnimationFrame(frame);
			}
			frame();
		});
		return { result };
	});
	try {
		await close();
		await content.waitFor({ state: "detached" });
		if (!await stayed.evaluate((watch) => watch.result)) {
			fail("the access card replaced its contents while closing");
		}
	} finally {
		await stayed.dispose();
	}
}

// Opening Advanced changes the scroll height even when the card is already
// full. The first answer should move the actions only by the field it adds.
async function checkAdvancedMotion(card: Locator) {
	const fold = card.locator("details.fold");
	await fold.locator("summary").click();
	await card.page().waitForFunction(() => {
		const details = document.querySelector(".session-issue-modal details.fold[open]");
		return details != null &&
			details.getBoundingClientRect().bottom + 1 >=
				details.querySelector(".well")!.getBoundingClientRect().bottom;
	});
	const depth = fold.locator('input[name="sessionSharingDepthLabel"]');
	const actions = card.getByRole("button", { name: text.create, exact: true }).locator("..");
	const before = await actions.evaluate((node) => (node as HTMLElement).offsetTop);
	await depth.and(card.locator('[value="count"]')).locator("..").click();
	const { shift, starts } = await actions.evaluate((node, before) => ({
		shift: before - (node as HTMLElement).offsetTop,
		starts: node.getAnimations().flatMap(({ effect }) => {
			const from = effect instanceof KeyframeEffect && effect.getKeyframes()[0]?.transform;
			return typeof from === "string" ? [new DOMMatrix(from).m42] : [];
		}),
	}), before);
	if (shift >= 0 || starts.some((start) => Math.abs(start - shift) > 2)) {
		fail(`Advanced moved the actions from ${starts} for a field shift of ${shift}px`);
	}
	await depth.and(card.locator('[value="none"]')).locator("..").click();
}

export async function proveManagedAccessEditor(browser: Browser, owner: Page, httpPort: number, control: string) {
	await owner.click("#settingsBtn");
	await owner.click("#sessionTab");
	await owner.click("#sessionAccessOpen");
	const access = owner.locator(".session-access-modal");
	await holdControl(owner, control);
	const controls = access.locator("li.entry")
		.filter({ has: owner.getByRole("button", { name: text.manage, exact: true }) });
	// Issuance appends another held control. Keep observing the original issuer.
	const held = controls.nth(await controls.count() - 1);
	await held.getByRole("button", { name: text.manage, exact: true }).waitFor();
	const viewport = owner.viewportSize();
	await owner.setViewportSize({ width: 320, height: 844 });
	const escaped = await access.locator(".entry-head .actions").evaluateAll((groups) =>
		groups.flatMap((group) => {
			const row = group.closest(".entry")!.getBoundingClientRect();
			return [...group.querySelectorAll("button")].flatMap((button) => {
				const box = button.getBoundingClientRect();
				return box.left < row.left - 1 || box.right > row.right + 1 ? [button.textContent] : [];
			});
		})
	);
	if (escaped.length !== 0) fail(`access actions escape their row on a phone: ${escaped.join(", ")}`);
	await held.getByRole("button", { name: text.issueAsk, exact: true }).click();
	const issuing = owner.locator(".session-issue-modal");
	await checkAdvancedMotion(issuing);
	if (viewport != null) await owner.setViewportSize(viewport);
	await owner.fill("#sessionAccessLabel", "Page observer");
	// The issuer keeps full management of what it creates; nothing here has to
	// be ticked for the new access to stay inspectable, editable and revocable.
	await issuing.getByRole("button", { name: text.create, exact: true }).click();
	const linkField = issuing.getByRole("button", { name: text.copyAccess, exact: true });
	await linkField.waitFor().catch(async () =>
		fail(`workspace issuance did not publish access: ${await issuing.innerText()}`)
	);
	const link = (await linkField.locator(".copy-field-text").textContent())?.trim() ?? "";
	if (!link.startsWith("ocapn://") || link === control) fail("editor did not publish separate workspace use");
	await closeCard(linkField, () => issuing.getByRole("button", { name: text.done, exact: true }).click());
	await held.getByRole("button", { name: text.issueAsk, exact: true }).waitFor().catch(() =>
		fail("a finished issuance left its control asking to resume it")
	);
	await access.locator("li.entry").filter({ hasText: "Page observer" }).waitFor({ timeout: 10_000 }).catch(
		async () => fail(`the issued access is not listed under its label: ${await access.innerText()}`),
	);
	await held.getByRole("button", { name: text.manage, exact: true }).click();
	const inventory = owner.getByRole("group", { name: text.descendantsTitle, exact: true });
	await closeCard(inventory.getByText("Page observer", { exact: true }), () => owner.keyboard.press("Escape"));
	const context = await browser.newContext();
	const observer = await context.newPage();
	try {
		await observer.goto(`http://127.0.0.1:${httpPort}/`);
		await observer.fill("#sessionSetupCapability", link);
		await Promise.all([observer.waitForNavigation(), observer.click("#sessionAttach")]);
		// The box with nothing typed in it folds away while it is closed.
		await observer.waitForSelector("form:not([data-sendable]) #line", { state: "attached" });
		await observer.locator("#roomList").getByText("mirror-one", { exact: true }).waitFor();
		await access.locator("li.entry").filter({ hasText: "Page observer" }).getByRole("button", {
			name: text.manage,
			exact: true,
		}).click();
		const editor = owner.locator(".session-grant-edit-modal");
		await editor.getByRole("button", { name: text.revokeAsk, exact: true }).waitFor();
		if (await editor.getByText(text.yourManagement, { exact: true }).count()) {
			fail("the issuer can forget its live revocation control");
		}
		await owner.fill("#sessionGrantLabel", "Page reviewer");
		await editor.getByRole("button", { name: text.saveLabel, exact: true }).click();
		await editor.getByText(text.committedEdit, { exact: true }).waitFor();
		await owner.keyboard.press("Escape");
		await editor.waitFor({ state: "hidden" });
		const opener = access.locator("li.entry").filter({ hasText: "Page reviewer" }).getByRole("button", {
			name: text.manage,
			exact: true,
		});
		if (!await opener.evaluate((button) => button === document.activeElement)) {
			fail("closing the committed grant editor did not return focus to its Manage control");
		}
		await access.getByRole("button", { name: "Close", exact: true }).click();
		await owner.click("#settingsClose");
		await owner.reload();
		await owner.waitForSelector("#settingsBtn");
		await owner.locator("#roomList").getByText("mirror-one", { exact: true }).click();
		await owner.click("#settingsBtn");
		await owner.click("#sessionTab");
		await owner.click("#sessionAccessOpen");
		await access.locator("li.entry").filter({ hasText: "Page reviewer" }).getByRole("button", {
			name: text.manage,
			exact: true,
		}).click();
		// A shared control is a narrower one of its own; this one may also
		// change permissions, which a label edit needs.
		await editor.getByRole("checkbox", { name: text.shareEdit }).check();
		if (await editor.getByText(text.yourManagement, { exact: true }).count()) {
			fail("reloading lost the protection for the issuer’s revocation control");
		}
		await editor.getByRole("button", { name: text.prepareControl, exact: true }).click();
		const controlField = editor.getByRole("button", { name: text.copyControl, exact: true });
		await controlField.waitFor();
		const childControl = (await controlField.locator(".copy-field-text").textContent())?.trim() ?? "";
		if (!childControl.startsWith("ocapn://") || childControl === link) {
			fail("management and workspace use were conflated");
		}
		// An observer can explicitly hold management without acquiring workspace
		// editing or custody powers from that management endpoint.
		await observer.click("#settingsBtn");
		await observer.click("#sessionTab");
		await observer.click("#sessionAccessOpen");
		const otherAccess = observer.locator(".session-access-modal");
		await otherAccess.getByText(text.noControl, { exact: true }).waitFor();
		// A session link dials, but must never install a management row. The
		// person can correct the paste without leaving the form.
		await observer.click("#sessionHoldOpen");
		const hold = observer.locator(".session-hold-modal");
		await observer.fill("#sessionControlUri", link);
		const add = hold.getByRole("button", { name: text.holdControl, exact: true });
		await add.click();
		const refusal = hold.getByText(LOCAL_REFUSALS["access-management-link"].summary, { exact: false });
		await refusal.waitFor();
		await otherAccess.getByText(text.noControl, { exact: true }).waitFor();
		await observer.fill("#sessionControlUri", childControl);
		await refusal.waitFor({ state: "detached" });
		await add.click();
		await hold.waitFor({ state: "hidden" });
		await otherAccess.getByRole("button", { name: text.manage, exact: true }).click();
		const otherEditor = observer.locator(".session-grant-edit-modal");
		await owner.fill("#sessionGrantLabel", "Preserved first draft");
		await observer.fill("#sessionGrantLabel", "Another viewer committed");
		await otherEditor.getByRole("button", { name: text.saveLabel, exact: true }).click();
		await otherEditor.getByText(text.committedEdit, { exact: true }).waitFor();
		await editor.getByRole("button", { name: text.saveLabel, exact: true }).click();
		await editor.getByRole("button", { name: text.reapply, exact: true }).waitFor();
		const nameEdit = editor.locator(".entry").filter({ has: owner.locator("#sessionGrantLabel") });
		await nameEdit.getByRole("button", { name: text.reapply, exact: true }).waitFor();
		await nameEdit.getByRole("button", { name: text.discard, exact: true }).waitFor();
		await nameEdit.getByText("Current name: Another viewer committed.", { exact: true }).waitFor();
		if (await owner.inputValue("#sessionGrantLabel") !== "Preserved first draft") {
			fail("conflict erased the label draft");
		}
		await editor.getByRole("button", { name: text.reapply, exact: true }).click();
		await editor.getByText(text.committedEdit, { exact: true }).waitFor();
		// Discarding a refused name leaves the permission being chosen beside it.
		const radios = otherEditor.getByRole("radio");
		const choice = radios.nth(
			await radios.evaluateAll((all) => all.findIndex((radio) => !radio.matches(":checked"))),
		);
		await choice.check();
		await observer.fill("#sessionGrantLabel", "Name to discard");
		await otherEditor.getByRole("button", { name: text.saveLabel, exact: true }).click();
		const discard = otherEditor.getByRole("button", { name: text.discard, exact: true });
		await discard.click();
		await discard.waitFor({ state: "detached" });
		if (!await choice.isChecked()) {
			fail("discarding a name dropped the permission chosen beside it");
		}
		// Removing a live control from the list asks first, and lets go only of
		// the management: the access it managed keeps working below.
		await otherEditor.getByRole("button", { name: text.removeAsk, exact: true }).click();
		await otherEditor.getByText(text.removeSaid, { exact: true }).waitFor();
		await otherEditor.getByRole("button", { name: text.forget, exact: true }).click();
		await otherEditor.waitFor({ state: "hidden" }).catch(async () =>
			fail(`removing a held control did not settle: ${await otherEditor.innerText()}`)
		);
		await otherAccess.getByText(text.noControl, { exact: true }).waitFor();
		// The retained management link works again in the same session.
		await holdControl(observer, childControl);
		await otherAccess.getByRole("button", { name: text.manage, exact: true }).click();
		await otherEditor.getByRole("button", { name: text.removeAsk, exact: true }).click();
		await otherEditor.getByRole("button", { name: text.forget, exact: true }).click();
		await otherAccess.getByText(text.noControl, { exact: true }).waitFor();
		await otherAccess.getByRole("button", { name: "Close", exact: true }).click();
		await observer.click("#settingsClose");
		await observer.locator("#roomList").getByText("mirror-one", { exact: true }).click();
		await editor.getByRole("radio", { name: /^Collaborator/ }).check();
		await editor.getByRole("button", { name: text.savePermissions, exact: true }).click();
		await observer.waitForSelector("[data-sendable] #line");
		await observer.fill("#line", "Collaborator draft");
		await owner.waitForFunction(() =>
			(document.querySelector("#line") as HTMLTextAreaElement)?.value === "Collaborator draft"
		).catch(async () => fail(`collaborator draft did not sync: ${await observer.locator("body").innerText()}`));
		await say(observer, "Posted with collaborator access");
		for (const page of [owner, observer]) {
			await page.locator(".bubble").filter({ hasText: "Posted with collaborator access" }).first().waitFor();
		}
		await waitForPostedLine(observer, "Posted with collaborator access");
		const posted = observer.locator(".row.mine .bubble").filter({ hasText: "Posted with collaborator access" });
		await openLineMenu(posted);
		await observer.getByRole("menuitem", { name: "Edit", exact: true }).click();
		await say(observer, "Edited with collaborator access");
		for (const page of [owner, observer]) {
			await page.locator(".bubble").filter({ hasText: "Edited with collaborator access" }).first().waitFor();
		}
		await observer.waitForSelector("#changing", { state: "detached" });
		await observer.setInputFiles("#filePick", {
			name: "collaborator.png",
			mimeType: "image/png",
			buffer: Buffer.from(png),
		});
		await observer.waitForSelector('.composer-file:has-text("collaborator.png")');
		await say(observer, "Uploaded with collaborator access");
		await waitForPostedLine(observer, "Uploaded with collaborator access");
		await owner.locator(".bubble").filter({ hasText: "Uploaded with collaborator access" }).locator("img")
			.waitFor();
		const upload = observer.locator(".bubble").filter({ hasText: "Uploaded with collaborator access" });
		await upload.locator(".attach .why").filter({ hasText: "This access doesn’t allow that action." }).waitFor();
		await say(observer, "After an unopened collaborator file");
		await owner.locator(".bubble").filter({ hasText: "After an unopened collaborator file" }).waitFor();
		await waitForPostedLine(observer, "After an unopened collaborator file");
		// Opening files is independent of participation. Granting it lets the
		// existing attachment retry its original selection without another post.
		await editor.getByRole("checkbox", { name: text.readFile, exact: true }).check();
		await editor.getByRole("button", { name: text.savePermissions, exact: true }).click();
		await editor.locator(".session-grant-permissions").getByText(text.committedEdit, { exact: true }).waitFor();
		await upload.getByRole("button", { name: /^Retry collaborator\.png,/ }).click();
		await upload.locator("img").waitFor();
		await observer.waitForFunction(() =>
			!document.querySelector(".draft-sync") &&
			(document.querySelector("#line") as HTMLTextAreaElement)?.value === ""
		).catch(async () => fail(`collaborator post did not complete: ${await observer.locator("body").innerText()}`));
		await editor.getByRole("radio", { name: /^Administrator/ }).check();
		await editor.getByRole("button", { name: text.savePermissions, exact: true }).click();
		await editor.locator(".session-grant-permissions").getByText(text.committedEdit, { exact: true }).waitFor();
		await proveNamedJoining(owner, observer);
		await editor.getByRole("radio", { name: /^Observer/ }).check();
		await editor.getByRole("radio", { name: /^None/ }).check();
		await editor.getByRole("button", { name: text.savePermissions, exact: true }).click();
		await observer.waitForSelector("form:not([data-sendable]) #line", { state: "attached" });
		await editor.getByRole("switch", { name: text.activeLabel, exact: true }).click();
		await observer.locator(".session-paused-notice").waitFor().catch(async () =>
			fail(
				`paused view did not settle: editor=${await editor.innerText()} observer=${await observer.locator(
					"body",
				).innerText()}`,
			)
		);
		await observer.getByText(sessionAccessNext.paused, { exact: true }).waitFor();
		if (await observer.locator("#joinForm").count()) fail("paused access still offers a form to join a room");
		await observer.getByRole("button", { name: openSessionSettings }).click();
		await observer.locator("#sessionTab[aria-selected=true]").waitFor();
		await observer.click("#settingsClose");
		await observer.reload();
		await observer.locator(".session-paused-notice").waitFor().catch(async () =>
			fail(`paused reload did not settle: ${await observer.locator("body").innerText()}`)
		);
		await editor.getByRole("switch", { name: text.activeLabel, exact: true }).click();
		await observer.locator(".session-paused-notice").waitFor({ state: "detached" });
		await observer.locator("#roomList").getByText("mirror-one", { exact: true }).waitFor();
		await editor.getByRole("button", { name: text.revokeAsk, exact: true }).click();
		await editor.getByRole("button", { name: text.revoke, exact: true }).click();
		await observer.getByText(sessionNotices.revoked, { exact: true }).waitFor();
		await observer.getByText(sessionAccessNext.revoked, { exact: true }).waitFor();
		// Revoking takes the row off the list, the access it was created from
		// stops showing it, and the removal survives a reload.
		await editor.waitFor({ state: "hidden" }).catch(async () =>
			fail(`revoking did not take the access off the list: ${await editor.innerText()}`)
		);
		// The reapplied draft is the label this access ended with.
		const revoked = access.locator("li.entry").filter({ hasText: "Preserved first draft" });
		await revoked.waitFor({ state: "detached" });
		await owner.reload();
		await owner.waitForSelector("#settingsBtn");
		await owner.click("#settingsBtn");
		await owner.click("#sessionTab");
		await owner.click("#sessionAccessOpen");
		const issuer = access.locator("li.entry")
			.filter({ has: owner.getByRole("button", { name: text.issueAsk, exact: true }) }).last();
		await issuer.waitFor();
		if (await revoked.count() !== 0) fail("a removed control came back after reload");
		await issuer.getByRole("button", { name: text.manage, exact: true }).click();
		// The section shows while its list is read and goes once the read finds
		// nothing usable, so its leaving says the list was read.
		await editor.waitFor();
		await editor.getByText(text.descendantsTitle, { exact: true }).waitFor({ state: "detached" }).catch(
			async () => fail(`the issuer still lists accesses created from it: ${await editor.innerText()}`),
		);
		if (await editor.locator("li.entry").filter({ hasText: "Preserved first draft" }).count() !== 0) {
			fail(`the issuer still shows the revoked access: ${await editor.innerText()}`);
		}
	} finally {
		await context.close();
	}
}

async function proveNamedJoining(owner: Page, visitor: Page): Promise<void> {
	const room = "shared-access-room";
	async function open() {
		await visitor.click("#newRoomBtn");
		await visitor.fill("#newRoomInput", room);
		await visitor.press("#newRoomInput", "Enter");
		await namedRoomRow(visitor, room, true, "membership-joined").waitFor({ timeout: 15_000 }).catch(async () =>
			fail(`named join through shared access failed: ${await visitor.locator("body").innerText()}`)
		);
		await visitor.waitForFunction((room) => {
			const line = document.querySelector<HTMLTextAreaElement>("#line");
			return document.querySelector("#roomName")?.textContent === room && line != null &&
				line.matches("[data-sendable] #line");
		}, room);
	}
	async function leave() {
		await say(visitor, "/leave");
		await confirmRoomDeletion(visitor, room);
		await namedRoomRow(visitor, room, false, "membership-joined").waitFor({ state: "detached" });
	}
	// The directory belongs to the original session link. This viewer holds a
	// separately issued grant. Making a room by an absent name, twice, must
	// work without substituting the directory's initiating source. Both
	// pages show one session, which holds the room's only seat, so leaving
	// deletes the room and its name makes it again.
	await open();
	await say(visitor, "Created through shared access");
	await waitForPostedLine(visitor, "Created through shared access");
	await leave();
	await open();
	await say(visitor, "Rejoined through shared access");
	await waitForPostedLine(visitor, "Rejoined through shared access");
	await namedRoomRow(owner, room, false, "membership-joined").waitFor();
	const screenshot = Deno.env.get("GLOWCAP_MANAGED_ACCESS_SCREENSHOT");
	if (screenshot != null) await visitor.screenshot({ path: screenshot, fullPage: true });
	await leave();
	await namedRoomRow(visitor, "mirror-one").click();
	await visitor.waitForSelector("[data-sendable] #line");
}

/** Open the hold card from Session access, hold `control` there, and wait for it to close. */
export async function holdControl(tab: Page, control: string) {
	await tab.click("#sessionHoldOpen");
	const card = tab.locator(".session-hold-modal");
	await tab.fill("#sessionControlUri", control);
	await card.getByRole("button", { name: text.holdControl, exact: true }).click();
	await card.waitFor({ state: "hidden" }).catch(async () =>
		fail(`holding a management control did not settle: ${await card.innerText()}`)
	);
}
