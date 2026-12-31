// The agent header keeps settings reachable at desktop and phone widths.
import type { Locator, Page } from "playwright";
import { liveSharedSettings } from "../../lib/text/live_opened.ts";
import { waitForFiniteAnimations } from "../support/animations.ts";

export async function proveAgentHeader(page: Page, dialog: Locator): Promise<void> {
	for (const width of [1100, 320]) {
		await page.setViewportSize({ width, height: 740 });
		await dialog.locator(".modal-head").evaluate((node, hint) => {
			const actions = node.querySelector(".modal-head-actions")!;
			const settings = actions.querySelector(".live-thread-settings")!;
			const close = actions.querySelector("button.modal-head-close")!;
			// Exercise a shared session in the live head, including a
			// hyphenated name that can break when the controls get squeezed.
			const note = document.createElement("p");
			note.className = "live-meta guidance";
			note.textContent = hint;
			const model = settings.querySelector(".live-setting-value")!;
			const current = model.textContent;
			try {
				model.textContent = "review-model";
				actions.insertBefore(note, close);
				const title = node.querySelector("h2")!.getBoundingClientRect();
				const dismiss = close.getBoundingClientRect();
				const controls = settings.getBoundingClientRect();
				const guidance = note.getBoundingClientRect();
				if (title.right > dismiss.left || title.bottom <= dismiss.top || title.top >= dismiss.bottom) {
					throw new Error("The close control moved off the title row");
				}
				if (
					guidance.top < Math.max(dismiss.bottom, controls.bottom) ||
					node.scrollWidth > node.clientWidth
				) {
					throw new Error("Shared settings must have a separate, contained disclosure");
				}
				if (
					model.scrollWidth > model.clientWidth ||
					model.clientHeight > parseFloat(getComputedStyle(model).lineHeight) + 1
				) {
					throw new Error("A short model name was clipped or split");
				}
				if (
					globalThis.innerWidth > 820 &&
					(controls.top >= title.bottom || controls.right > dismiss.left)
				) {
					throw new Error("Desktop settings must fit between the title and close button");
				}
				for (const part of settings.children) {
					if (getComputedStyle(part, "::after").content === '"·"') {
						throw new Error("Extra pill separator");
					}
				}
			} finally {
				model.textContent = current;
				note.remove();
			}
		}, liveSharedSettings);
	}
	await waitForFiniteAnimations(page);
	await dialog.locator(".live-thread-settings").evaluate((settings) => {
		if (!matchMedia("(pointer: coarse)").matches) throw new Error("Expected a touch screen");
		// Simulate a second setting below a model from a longer catalog.
		// Its invisible touch margin must leave the model fully tappable.
		const holder = settings.querySelector(".live-setting-holder")!;
		const label = holder.querySelector(".live-setting-value")!;
		const current = label.textContent;
		const effort = holder.cloneNode(true) as HTMLElement;
		effort.querySelector(".live-setting-value")!.textContent = "medium";
		try {
			label.textContent = "provider-model-sophisticated";
			holder.after(effort);
			const model = holder.querySelector("button")!;
			const top = model.getBoundingClientRect();
			const bottom = effort.querySelector("button")!.getBoundingClientRect();
			const left = Math.max(top.left, bottom.left);
			const right = Math.min(top.right, bottom.right);
			if (bottom.top < top.bottom || left >= right) throw new Error("Expected stacked settings");
			const hit = document.elementFromPoint((left + right) / 2, top.bottom - 3);
			if (!model.contains(hit)) throw new Error("A wrapped setting intercepts taps on the model");
		} finally {
			label.textContent = current;
			effort.remove();
		}
	});
	const model = dialog.getByRole("button", { name: /^Model:/ });
	const choices = page.getByRole("menu", { name: "Model", exact: true });
	const selected = choices.getByRole("menuitemradio", { checked: true }).and(page.locator(":focus"));
	// This agent offers just one setting. Tab should reach the
	// dismiss beside it, even with focus inside the portal.
	await model.tap();
	await selected.waitFor();
	await page.keyboard.press("Tab");
	await choices.waitFor({ state: "hidden" });
	await dialog.locator(".modal-head-close:focus").waitFor();
	await page.keyboard.press("Shift+Tab");
	await model.and(page.locator(":focus")).waitFor();
	await page.keyboard.press("Enter");
	await selected.waitFor();
	const fits = await choices.evaluate(async (menu) => {
		const row = menu.querySelector("button")!;
		if (row.offsetHeight < parseFloat(getComputedStyle(row).getPropertyValue("--hit"))) {
			throw new Error("A model row is smaller than the touch target");
		}
		// Long provider names and many models must still fit a phone.
		for (let i = 0; i < 24; i++) {
			const extra = row.cloneNode(true) as HTMLButtonElement;
			extra.lastElementChild!.textContent = "long-provider-name-".repeat(4);
			menu.append(extra);
		}
		const last = menu.lastElementChild as HTMLButtonElement;
		const view = visualViewport!;
		const reachable = () => {
			last.focus();
			const box = menu.getBoundingClientRect();
			const end = last.getBoundingClientRect();
			return menu.scrollWidth <= menu.clientWidth && box.left >= 0 &&
				box.right <= globalThis.innerWidth &&
				box.top >= view.offsetTop && box.bottom <= view.offsetTop + view.height &&
				end.bottom <= box.bottom &&
				end.top >= box.top;
		};
		if (!reachable()) return false;
		// The keyboard can shrink and pan the visible area while the menu is open.
		const anchor = document.querySelector<HTMLElement>(".live-setting-holder:has([aria-expanded=true])")!;
		const resize = async () => {
			view.dispatchEvent(new Event("resize"));
			await new Promise<void>((resolve) => requestAnimationFrame(() => resolve()));
		};
		try {
			Object.defineProperty(view, "height", { configurable: true, value: 320 });
			Object.defineProperty(view, "offsetTop", { configurable: true, value: 44 });
			await resize();
			row.focus();
			if (!reachable()) return false;
			// Force the other placement with only a few pixels below the trigger.
			const offset = view.offsetTop + view.height - anchor.getBoundingClientRect().bottom - 4;
			anchor.style.translate = `0 ${offset}px`;
			globalThis.dispatchEvent(new Event("resize"));
			row.focus();
			return reachable();
		} finally {
			anchor.style.removeProperty("translate");
			Reflect.deleteProperty(view, "height");
			Reflect.deleteProperty(view, "offsetTop");
			await resize();
		}
	});
	if (!fits) throw new Error("the last model cannot be reached on a phone");
	await page.keyboard.press("Escape");
}
