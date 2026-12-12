// Measure the outgoing cover and the incoming opening screen in their own
// documents. A blank cover can never satisfy the outgoing measurement, and
// the cover says what the incoming screen says first, so the reload changes
// nothing a reader can see.
import type { Page } from "playwright";

export async function watchAttachHandoff(page: Page): Promise<() => Promise<void>> {
	const key = "proof.attach-handoff";
	function sample({ key, phase }: { key: string; phase: "leaving" | "opening" }) {
		const check = () => {
			const wait = document.querySelector(".boot-wait");
			if (document.documentElement?.dataset.boot !== phase || !wait) return;
			const box = wait.getBoundingClientRect();
			if (!box.width || !box.height || getComputedStyle(wait.parentElement!).position !== "fixed") return;
			const status = wait.querySelector('[role="status"]');
			const note = status?.querySelector("#bootNote");
			if (!note?.textContent) return;
			if (phase === "leaving") {
				if (wait.querySelector(".boot-why")) throw new Error("The handoff repeated an earlier startup failure");
				const dialog = wait.closest("dialog:modal");
				if (
					!dialog?.contains(document.activeElement) || dialog.getAttribute("aria-labelledby") !== note.id
				) return;
				const line = note.getBoundingClientRect();
				if (!note.contains(document.elementFromPoint(line.x + line.width / 2, line.y + line.height / 2))) {
					return;
				}
			}
			sessionStorage.setItem(
				key + phase,
				JSON.stringify({
					note: note.textContent,
					aside: wait.querySelector(".boot-aside")?.textContent ?? "",
					x: box.x + box.width / 2 - innerWidth / 2,
					y: box.y + box.height / 2 - innerHeight / 2,
				}),
			);
			observer.disconnect();
		};
		const observer = new MutationObserver(check);
		observer.observe(document, {
			childList: true,
			subtree: true,
			attributes: true,
			attributeFilter: ["data-boot"],
		});
		check();
	}
	await page.addInitScript(sample, { key, phase: "opening" as const });
	await page.evaluate(sample, { key, phase: "leaving" as const });
	return async () => {
		const notes: string[] = [];
		for (const phase of ["leaving", "opening"]) {
			const raw = await page.evaluate((k) => sessionStorage.getItem(k), key + phase);
			if (!raw) throw new Error(`Attach showed no loader during ${phase}`);
			const { note, aside, x, y } = JSON.parse(raw);
			if (Math.abs(x) > 2 || Math.abs(y) > 2) {
				throw new Error(`Attach loader was off center during ${phase} by ${x}, ${y}px`);
			}
			if (!aside) throw new Error(`Attach showed no aside during ${phase}`);
			notes.push(`${note} ${aside}`);
		}
		if (notes[0] !== notes[1]) {
			throw new Error(`Attach's cover said "${notes[0]}", and the next page opened saying "${notes[1]}"`);
		}
	};
}

/** A saved tab identity that the browser cannot use refuses before selecting
 * a workspace. The keyboard user returns to the same, correctable form. */
export async function proveRefusedAttachFocus(page: Page): Promise<void> {
	await page.evaluate(() => sessionStorage.setItem("rooms.managed-tab", "invalid/tab"));
	const attach = page.locator("#sessionAttach");
	await attach.focus();
	await attach.press("Enter");
	await page.locator("#sessionSetupCapabilitySaid").waitFor();
	await page.waitForFunction(() => document.activeElement?.id === "sessionAttach");
	await page.evaluate(() => sessionStorage.removeItem("rooms.managed-tab"));
}
