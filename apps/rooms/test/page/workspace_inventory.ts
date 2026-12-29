import type { Browser, Page } from "playwright";
import { workspaceStorageMissing } from "../../lib/text/saved_workspaces.ts";
import { savedWorkspaceTitle, sessionDeleteAsk, sessionDeleteCommit } from "../../lib/text/session.ts";
import { fail } from "../support/fail.ts";
import { establishLocalSession } from "../support/session_setup.ts";

/** Deny the device-wide inventory while leaving ordinary IndexedDB requests available. */
export async function refuseDatabaseEnumeration(page: Page): Promise<void> {
	await page.addInitScript(() => {
		Object.defineProperty(indexedDB, "databases", {
			value: () => Promise.reject(new DOMException("Inventory unavailable", "NotAllowedError")),
		});
	});
}

export async function proveWorkspaceInventory(browser: Browser, port: number): Promise<void> {
	const context = await browser.newContext();
	const origin = `http://127.0.0.1:${port}/`;
	try {
		const first = await context.newPage();
		await refuseDatabaseEnumeration(first);
		await first.goto(origin);
		await first.locator("#sessionSetup").waitFor();
		const databases = await first.evaluate(() => IDBFactory.prototype.databases.call(indexedDB));
		if (databases.length !== 0) fail("first-use inventory created a database before session choice");
		await first.evaluate(async () => {
			localStorage.setItem("rooms.workspace-starting.incomplete-start", "yes");
			await new Promise<void>((resolve, reject) => {
				const pending = indexedDB.open("rooms-session-incomplete-start");
				pending.onsuccess = () => {
					pending.result.close();
					resolve();
				};
				pending.onerror = () => reject(pending.error);
			});
		});
		// This tab can enumerate databases. The unfinished Store still cannot resume.
		const interrupted = await context.newPage();
		await interrupted.goto(origin);
		await first.evaluate(() => globalThis.dispatchEvent(new Event("focus")));
		await first.locator("#deleteWorkspace-incomplete-start").click();
		await first.locator("#keepWorkspace-incomplete-start").focus();
		await interrupted.locator("#deleteWorkspace-incomplete-start").click();
		await interrupted.locator('input[value="incomplete-start"]:disabled').waitFor();
		await interrupted.locator("#commitDeleteWorkspace-incomplete-start").click();
		await interrupted.locator('input[value="incomplete-start"]').waitFor({ state: "detached" });
		await first.evaluate(() => globalThis.dispatchEvent(new Event("focus")));
		await first.locator('input[value="incomplete-start"]').waitFor({ state: "detached" });
		await first.locator("#sessionUseLocal:focus").waitFor();
		await interrupted.close();
		await first.close();

		const large = await context.newPage();
		await large.addInitScript(() => {
			const names = Array.from({ length: 513 }, (_, i) => ({ name: `rooms-session-inventory-${i}`, version: 1 }));
			Object.defineProperty(indexedDB, "databases", { value: () => Promise.resolve(names) });
			const eraseDatabase = indexedDB.deleteDatabase.bind(indexedDB);
			const erased: string[] = [];
			Object.defineProperty(globalThis, "proofErased", { value: erased });
			indexedDB.deleteDatabase = (name) => {
				erased.push(name);
				return eraseDatabase(name);
			};
		});
		await large.goto(origin);
		const choices = large.getByRole("radiogroup", { name: savedWorkspaceTitle });
		await choices.waitFor();
		if (await choices.getByRole("radio").count() !== 513) fail("the list hid saved workspaces");
		// However many there are, the list scrolls inside a bounded box and the
		// act under it stays in reach.
		const box = await choices.boundingBox();
		const view = large.viewportSize();
		if (box == null || view == null || box.height > view.height / 2) {
			fail(`513 saved workspaces drew a list ${box?.height}px tall`);
		}
		await large.evaluate(() => sessionStorage.setItem("rooms.delete-browser-data", "yes"));
		await large.reload();
		// Deleting browser data reaches every one of them, however many.
		await large.waitForFunction(() => Reflect.get(globalThis, "proofErased").includes("rooms-history"));
		const erased = await large.evaluate(() =>
			Reflect.get(globalThis, "proofErased").filter((name: string) => name.startsWith("rooms-session-inventory-"))
				.length
		);
		if (erased !== 513) fail(`deleting browser data erased ${erased} of 513 saved workspaces`);
		if (await large.locator(".session-setup-inner > .said[data-kind=failure]").count() !== 0) {
			fail("deleting 513 saved workspaces showed a failure");
		}
	} finally {
		await context.close();
	}
	await proveProfilePreflight(browser, origin);
}

async function proveProfilePreflight(browser: Browser, origin: string): Promise<void> {
	const context = await browser.newContext();
	const create = async () => {
		const page = await context.newPage();
		await page.goto(origin + "revision");
		await page.evaluate(() => sessionStorage.setItem("rooms.managed-tab", "profile-proof-setup"));
		await page.goto(origin);
		await establishLocalSession(page);
		const id = await page.evaluate(() => sessionStorage.getItem("rooms.managed-tab"));
		await page.close();
		if (id == null) fail("the new workspace has no identity");
		return id;
	};
	const databases = (page: Page) =>
		page.evaluate(async () =>
			(await indexedDB.databases()).map(({ name }) => name).filter((name) => name?.startsWith("rooms-")).sort()
		);
	try {
		const [closedId, heldId] = [await create(), await create()].sort();
		const held = await context.newPage();
		await held.goto(origin + "revision");
		await held.evaluate((id) => sessionStorage.setItem("rooms.managed-tab", id), heldId);
		await held.goto(origin);
		await held.locator("#joinBtn").waitFor();
		const setup = await context.newPage();
		await setup.goto(origin);
		await setup.locator("#sessionSetup").waitFor();
		const before = await databases(setup);
		if (!before.includes(`rooms-session-${closedId}`) || !before.includes(`rooms-session-${heldId}`)) {
			fail("profile reset proof did not establish both workspaces");
		}
		const erase = async () => {
			await setup.locator(".session-setup-advanced summary").click();
			await setup.getByRole("button", { name: sessionDeleteAsk }).click();
			await Promise.all([
				setup.waitForNavigation({ waitUntil: "domcontentloaded" }),
				setup.getByRole("button", { name: sessionDeleteCommit, exact: true }).click(),
			]);
			await setup.locator("#sessionSetup").waitFor();
		};
		await erase();
		await setup.locator(".session-setup-inner > .said[data-kind=failure]").waitFor();
		if (JSON.stringify(await databases(setup)) !== JSON.stringify(before)) {
			fail("a held workspace was discovered after profile reset had already removed data");
		}
		await held.close();
		await setup.addInitScript((heldId) => {
			if (sessionStorage.getItem("proof-refuse-profile-deletion") == null) return;
			sessionStorage.removeItem("proof-refuse-profile-deletion");
			const eraseDatabase = indexedDB.deleteDatabase.bind(indexedDB);
			indexedDB.deleteDatabase = (name) => {
				if (name === `rooms-session-${heldId}`) throw new DOMException("Proof refused the second database");
				return eraseDatabase(name);
			};
		}, heldId);
		await setup.evaluate((closedId) => {
			localStorage.removeItem(`rooms.workspace-choice.${closedId}`);
			sessionStorage.setItem("proof-refuse-profile-deletion", "yes");
		}, closedId);
		await erase();
		await setup.getByText("Proof refused the second database", { exact: false }).waitFor();
		if ((await databases(setup)).includes(`rooms-session-${closedId}`)) {
			fail("the partial reset did not remove the first Store");
		}
		await setup.locator(".choice-row").filter({
			has: setup.locator(`input[value="${closedId}"]:disabled`),
			hasText: workspaceStorageMissing,
		}).waitFor();
		await erase();
		if ((await databases(setup)).length !== 0) fail("profile reset still held data after the competing tab closed");
		await establishLocalSession(setup);
		const fresh = await setup.evaluate(() => sessionStorage.getItem("rooms.managed-tab"));
		if (fresh == null || fresh === heldId || fresh === closedId) {
			fail("the next local workspace reused an identity from before the profile reset");
		}
	} finally {
		await context.close();
	}
}
