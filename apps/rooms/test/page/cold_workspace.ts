// A new document in the same browser profile has no tab identity. Exercise
// reopening the real Store with and without a saved workspace choice.
import type { Browser, Page } from "playwright";
import { joinAs, ROOM } from "../support/join.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { fail } from "../support/fail.ts";
import { refuseDatabaseEnumeration } from "./workspace_inventory.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import { until } from "../support/wait.ts";
import { deletingWorkspace, separateWorkspace } from "../../lib/text/saved_workspaces.ts";
import { savedWorkspaceTitle, sessionUnreadableSay } from "../../lib/text/session.ts";
import { resumeWorkspace, workspaceDeleteCommit } from "../../lib/text/workspaces.ts";

export async function proveColdWorkspace(browser: Browser, port: number): Promise<void> {
	const context = await browser.newContext();
	const origin = `http://127.0.0.1:${port}/`;
	const draft = "Keep this unsent draft across a cold launch";
	const restored = async (page: Page) => {
		await namedRoomRow(page, ROOM).waitFor();
		await page.waitForFunction(
			(text) => document.querySelector<HTMLTextAreaElement>("#line")?.value === text,
			draft,
		);
	};
	try {
		const owner = await joinAs(browser, port, "cold-member", { context });
		const id = await owner.evaluate(() => sessionStorage.getItem("rooms.managed-tab"));
		if (!id) throw new Error("the open workspace has no identity");
		await owner.fill("#line", draft);
		const other = await context.newPage();
		await other.goto(origin);
		await other.locator("#savedWorkspaceFailure").waitFor();
		const refusal = await other.locator("#savedWorkspaceFailure").innerText();
		if (!refusal.includes("already open in another tab") || !refusal.includes("Close its other tab")) {
			fail("workspace contention did not explain how to resume in this tab");
		}
		if (await other.locator("#line").count()) fail("two pages opened the same local workspace");
		// Setup offers no act that the store would refuse. A separate workspace
		// leaves the first writer's identity and its draft intact.
		if (await other.getByRole("button", { name: resumeWorkspace }).count()) {
			fail("setup offered to resume a workspace another tab holds");
		}
		if (
			!await other.locator("#sessionUseLocal").isDisabled() ||
			!await other.locator("#sessionAttach").isDisabled() ||
			await other.getByRole("button", { name: separateWorkspace }).getAttribute("data-variant") !== "primary"
		) {
			fail("setup offered a held workspace ahead of a separate workspace");
		}
		await Promise.all([
			other.waitForNavigation(),
			other.getByRole("button", { name: separateWorkspace }).click(),
		]);
		await establishLocalSession(other);
		const otherId = await other.evaluate(() => sessionStorage.getItem("rooms.managed-tab"));
		if (!otherId || otherId === id) {
			fail("the separate workspace reused the occupied identity");
		}
		await other.close();
		await owner.reload();
		await restored(owner);
		await owner.close();
		const cold = await context.newPage();
		await cold.goto(origin);
		await restored(cold);
		if (await cold.evaluate(() => sessionStorage.getItem("rooms.managed-tab")) !== id) {
			fail("cold startup replaced the local identity");
		}
		// The workspace remains in IndexedDB after both its choice marker
		// and the browser's last-opened preference are removed.
		await cold.evaluate((id) => {
			localStorage.removeItem("rooms.last-workspace");
			localStorage.removeItem(`rooms.workspace-choice.${id}`);
		}, id);
		await cold.close();
		const unmarked = await context.newPage();
		await refuseDatabaseEnumeration(unmarked);
		await unmarked.addInitScript(() => {
			const frame = () => {
				const boot = document.querySelector("#boot");
				const root = document.querySelector("#root");
				if (
					boot && root && document.documentElement.dataset.boot === "done" &&
					Number(getComputedStyle(boot).opacity) > 0.02 && Number(getComputedStyle(root).opacity) > 0.02
				) {
					document.documentElement.dataset.proofLayerOverlap = "yes";
				}
				if (boot || document.documentElement?.dataset.boot !== "done") requestAnimationFrame(frame);
			};
			requestAnimationFrame(frame);
		});
		const roomAddress = new URL(`room/${encodeURIComponent(ROOM)}`, origin).href;
		await unmarked.goto(roomAddress);
		await unmarked.setViewportSize({ width: 390, height: 844 });
		const choices = unmarked.getByRole("radiogroup", { name: savedWorkspaceTitle });
		await choices.getByRole("radio", { name: `Workspace ${id.slice(0, 8)}` }).waitFor();
		await unmarked.locator("#boot").waitFor({ state: "detached" });
		if (await unmarked.locator("html").getAttribute("data-proof-layer-overlap")) {
			fail("the opening status and recovery controls were visible in the same frame");
		}
		const resumeButton = unmarked.getByRole("button", { name: resumeWorkspace });
		if (
			await resumeButton.getAttribute("data-variant") !== "primary" ||
			await unmarked.locator("#sessionUseLocal").getAttribute("data-variant") === "primary"
		) {
			fail("the recovery picker gave a new local session equal priority to the saved workspace");
		}
		if (await choices.getByRole("radio").count() !== 2) fail("setup lost one of the saved workspaces");
		const copy = await unmarked.locator("#savedWorkspaceTitle").boundingBox();
		if (!copy || copy.width < 180 || copy.x + copy.width > 390) fail("the mobile recovery heading has no room");
		await choices.getByRole("radio", { name: `Workspace ${id.slice(0, 8)}` }).check();
		const [resume] = await Promise.all([
			unmarked.waitForRequest((request) => request.isNavigationRequest()),
			unmarked.getByRole("button", { name: resumeWorkspace }).click(),
		]);
		if (resume.url() !== roomAddress) fail("resuming a saved workspace dropped the incoming room address");
		await unmarked.setViewportSize({ width: 1280, height: 720 });
		await restored(unmarked);
		// From an open workspace, Settings opens another in one reload, straight
		// into it, without passing through session setup.
		await unmarked.click("#settingsBtn");
		await unmarked.click("#sessionTab");
		await unmarked.click("#sessionBrowseWorkspaces");
		const list = unmarked.getByRole("radiogroup", { name: savedWorkspaceTitle });
		if (!await list.getByRole("radio", { name: `Workspace ${id.slice(0, 8)}` }).isChecked()) {
			fail("the workspace chooser did not start on the workspace this tab has open");
		}
		await list.getByRole("radio", { name: `Workspace ${otherId.slice(0, 8)}` }).check();
		let loads = 0;
		unmarked.on("load", () => loads++);
		await Promise.all([unmarked.waitForNavigation(), unmarked.click("#workspaceChoiceResume")]);
		await unmarked.locator("#joinBtn").waitFor();
		if (await unmarked.evaluate(() => sessionStorage.getItem("rooms.managed-tab")) !== otherId) {
			fail("the workspace chooser opened a different workspace than the one chosen");
		}
		if (loads !== 1) fail(`choosing a workspace took ${loads} page loads`);
		await unmarked.close();

		// Losing the private owner metadata must not mint a replacement
		// identity under the saved workspace name.
		const missing = await context.newPage();
		await missing.goto(origin + "revision");
		await missing.evaluate(async (id) => {
			const database = await new Promise<IDBDatabase>((resolve, reject) => {
				const request = indexedDB.open("rooms-history");
				request.onsuccess = () => resolve(request.result);
				request.onerror = () => reject(request.error);
			});
			try {
				await new Promise<void>((resolve, reject) => {
					const transaction = database.transaction("archive-meta", "readwrite");
					transaction.oncomplete = () => resolve();
					transaction.onerror = () => reject(transaction.error);
					transaction.objectStore("archive-meta").put({
						key: `session-owner:${id}`,
						value: new Uint8Array(),
					});
				});
				sessionStorage.setItem("rooms.managed-tab", id);
			} finally {
				database.close();
			}
		}, id);
		await missing.goto(origin);
		await missing.getByText(sessionUnreadableSay, { exact: true }).waitFor();
		await missing.goto(origin + "revision");
		await missing.evaluate(() =>
			new Promise<void>((resolve, reject) => {
				const deletion = indexedDB.deleteDatabase("rooms-history");
				deletion.onsuccess = () => resolve();
				deletion.onerror = () => reject(deletion.error);
			})
		);
		await missing.evaluate(({ id, otherId }) => {
			sessionStorage.setItem("rooms.managed-tab", id);
			localStorage.setItem("rooms.last-workspace", otherId);
		}, { id, otherId });
		// Database enumeration still reports the original Store. Its owner
		// needs to exist for Resume to offer that identity.
		await missing.goto(origin);
		await missing.getByRole("button", { name: separateWorkspace }).waitFor();
		await missing.locator(`input[value="${id}"]:disabled`).waitFor();
		const recovery = missing.getByRole("radio", { name: `Workspace ${id.slice(0, 8)}` });
		if (!await recovery.isChecked()) {
			fail("the recovery picker replaced the refused workspace with the most recently opened one");
		}
		if (await missing.locator("#joinBtn").count()) fail("missing identity opened as a new workspace");
	} finally {
		await context.close();
	}
	await proveWorkspaceDeletion(browser, port);
}

/** Deleting a saved workspace from the chooser takes its data and what the
 * page marked about it, and the workspace this tab holds offers no delete. A
 * tab that opens the workspace while the delete is asked refuses it in the
 * delete's own words with nothing taken, and the same question deletes it
 * once that tab closes. */
async function proveWorkspaceDeletion(browser: Browser, port: number) {
	const context = await browser.newContext();
	const origin = `http://127.0.0.1:${port}/`;
	const identity = (page: Page) => page.evaluate(() => sessionStorage.getItem("rooms.managed-tab") ?? "");
	try {
		const page = await joinAs(browser, port, "deleting-member", { context });
		const open = await identity(page);
		const spare = await context.newPage();
		await spare.goto(origin);
		await Promise.all([
			spare.waitForNavigation(),
			spare.getByRole("button", { name: separateWorkspace }).click(),
		]);
		await establishLocalSession(spare);
		const gone = await identity(spare);
		await spare.close();
		const errors: string[] = [];
		page.on("pageerror", (error) => errors.push(error.message));
		await page.click("#settingsBtn");
		await page.click("#sessionTab");
		await page.click("#sessionBrowseWorkspaces");
		const list = page.getByRole("radiogroup", { name: savedWorkspaceTitle });
		const row = list.getByRole("radio", { name: `Workspace ${gone.slice(0, 8)}` });
		await row.waitFor();
		if (await page.locator(`[id="deleteWorkspace-${open}"]`).count()) {
			fail("the chooser offered to delete the workspace this tab has open");
		}
		await page.click(`[id="deleteWorkspace-${gone}"]`);
		const knownLocks = await page.evaluate(() => navigator.locks.query());
		await page.evaluate((knownLocks) => {
			Object.defineProperty(navigator.locks, "query", {
				configurable: true,
				value: () => Promise.resolve(knownLocks),
			});
		}, knownLocks);
		// The spare was opened last, so a new tab opens it cold and holds it.
		const holder = await context.newPage();
		await holder.goto(origin);
		await establishLocalSession(holder);
		if (await identity(holder) !== gone) fail("a cold tab did not reopen the last workspace");
		const commit = page.getByRole("button", { name: workspaceDeleteCommit, exact: true });
		await commit.click();
		const refusal = page.locator(".workspace-choices .said");
		await refusal.waitFor();
		const held = deletingWorkspace.get("workspace-already-open");
		if (held == null || !(await refusal.innerText()).includes(held.summary)) {
			fail(`a held workspace's delete was refused as ${await refusal.innerText()}`);
		}
		if (!await page.evaluate(holding, gone)) fail("a refused delete took the workspace's data");
		const refresh = () => page.evaluate(() => globalThis.dispatchEvent(new Event("focus")));
		await page.evaluate(() => Reflect.deleteProperty(navigator.locks, "query"));
		await refresh();
		await page.locator(`#commitDeleteWorkspace-${gone}:disabled`).waitFor();
		await holder.close();
		await page.bringToFront();
		await until(
			() =>
				page.evaluate(
					async (gone) =>
						!(await navigator.locks.query()).held?.some(({ name }) =>
							name?.endsWith(`:rooms-session-${gone}`)
						),
					gone,
				),
			"the competing workspace lock to be released",
		);
		await refresh();
		const watching = await context.newPage();
		await watching.goto(origin + "revision");
		await watching.evaluate(() => sessionStorage.setItem("rooms.managed-tab", "watching-setup"));
		await watching.goto(origin);
		await watching.locator(`input[value="${gone}"]`).check();
		await watching.getByRole("button", { name: resumeWorkspace }).focus();
		const credentials = await page.evaluate(seedRetainedCredentials, { gone, open });
		await commit.click();
		await row.waitFor({ state: "detached" });
		await watching.evaluate(() => globalThis.dispatchEvent(new Event("focus")));
		await watching.locator(`input[value="${gone}"]`).waitFor({ state: "detached" });
		await watching.locator("#sessionUseLocal:focus").waitFor();
		await watching.close();
		const left = await page.evaluate(async (gone) => ({
			database: (await indexedDB.databases()).some(({ name }) => name === `rooms-session-${gone}`),
			marked: localStorage.getItem(`rooms.workspace-choice.${gone}`) != null,
			pending: localStorage.getItem(`rooms.workspace-deleting.${gone}`) != null,
		}), gone);
		if (left.database || left.marked || left.pending) {
			fail(`deleting a workspace left ${JSON.stringify(left)}`);
		}
		const retained = await page.evaluate(readMetadataKeys);
		if (retained.includes(credentials.gone) || retained.includes(`session-owner:${gone}`)) {
			fail("deleting a workspace left its private metadata");
		}
		if (!retained.includes(credentials.open) || !retained.includes(`session-owner:${open}`)) {
			fail("deleting a workspace took another workspace's private metadata");
		}
		await page.waitForFunction(() => document.activeElement?.matches(".workspace-choices input:checked") ?? false);
		if (errors.length > 0) fail(`deleting a workspace threw ${errors.join("; ")}`);
	} finally {
		await context.close();
	}
}

async function holding(gone: string): Promise<boolean> {
	return (await indexedDB.databases()).some(({ name }) => name === `rooms-session-${gone}`);
}

async function seedRetainedCredentials({ gone, open }: { gone: string; open: string }) {
	const database = await new Promise<IDBDatabase>((resolve, reject) => {
		const request = indexedDB.open("rooms-history");
		request.onsuccess = () => resolve(request.result);
		request.onerror = () => reject(request.error);
	});
	try {
		const transaction = database.transaction("archive-meta", "readwrite");
		const rows = transaction.objectStore("archive-meta");
		const keys = { gone: "", open: "" };
		await new Promise<void>((resolve, reject) => {
			transaction.oncomplete = () => resolve();
			transaction.onabort = () => reject(transaction.error);
			for (const scope of ["gone", "open"] as const) {
				const request = rows.get(`session-owner:${scope === "gone" ? gone : open}`);
				request.onsuccess = () => {
					// The exact owner identity in the private Bootstrap encoding.
					const bytes = (request.result.value as Uint8Array).subarray(56, 72);
					const key = "session-credentials:" +
						Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
					keys[scope] = key;
					rows.put({ key, value: new Uint8Array() });
				};
			}
		});
		return keys;
	} finally {
		database.close();
	}
}

async function readMetadataKeys(): Promise<string[]> {
	const database = await new Promise<IDBDatabase>((resolve, reject) => {
		const request = indexedDB.open("rooms-history");
		request.onsuccess = () => resolve(request.result);
		request.onerror = () => reject(request.error);
	});
	try {
		return await new Promise<string[]>((resolve, reject) => {
			const request = database.transaction("archive-meta").objectStore("archive-meta").getAllKeys();
			request.onsuccess = () => resolve(request.result.map(String));
			request.onerror = () => reject(request.error);
		});
	} finally {
		database.close();
	}
}
