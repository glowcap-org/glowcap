// A busy press keeps the keyboard. The notification toggle waits on the
// browser's permission prompt, which a proof can hold open, so it is the
// press whose busy time the proof controls.

import type { Page } from "playwright";
import { notifyChanging, notifyToggle } from "../../lib/text/settings.ts";
import { fail } from "../support/fail.ts";

/** Press the notification toggle from the keyboard with its permission prompt
 * held, require the keyboard to stay on it while it is busy, then answer the
 * prompt as a reader who declines. */
export async function busyToggleKeepsKeyboard(tab: Page): Promise<void> {
	await tab.evaluate(() => {
		const asked = Promise.withResolvers<NotificationPermission>();
		const permission = Object.getOwnPropertyDescriptor(Notification, "permission");
		const request = Object.getOwnPropertyDescriptor(Notification, "requestPermission");
		Object.defineProperty(Notification, "permission", { configurable: true, get: () => "default" });
		Object.defineProperty(Notification, "requestPermission", { configurable: true, value: () => asked.promise });
		Reflect.set(window, "__roomsNotifyAnswer", () => {
			if (permission != null) Object.defineProperty(Notification, "permission", permission);
			if (request != null) Object.defineProperty(Notification, "requestPermission", request);
			asked.resolve("denied");
		});
	});
	await tab.focus("#notifyToggle");
	await tab.keyboard.press("Enter");
	await tab.waitForSelector(`#notifyToggle[aria-label="${notifyChanging}"]`, { timeout: 5_000 })
		.catch(() => fail("the notification toggle did not wait on its permission"));
	const keyboard = await tab.evaluate(() => {
		const active = document.activeElement;
		return active == null ? "nothing" : active.id === "" ? active.tagName : active.id;
	});
	if (keyboard !== "notifyToggle") fail(`a busy notification toggle dropped the keyboard to ${keyboard}`);
	await tab.evaluate(() => {
		const answer: unknown = Reflect.get(window, "__roomsNotifyAnswer");
		if (typeof answer === "function") answer();
	});
	await tab.waitForSelector(`#notifyToggle[aria-label="${notifyToggle}"]`, { timeout: 5_000 })
		.catch(() => fail("the notification toggle stayed busy after its permission was answered"));
}
