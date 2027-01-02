// A busy press keeps the keyboard. The notification toggle waits on the
// browser's permission prompt, which a proof can hold open, so it is the
// press whose busy time the proof controls. A field whose form is sending
// keeps it too, for as long as the caller holds the form's request.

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
		let requests = 0;
		Object.defineProperty(Notification, "requestPermission", {
			configurable: true,
			value: () => {
				Reflect.set(window, "__roomsNotifyRequests", ++requests);
				return asked.promise;
			},
		});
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
	await tab.click("#helpBtn");
	await tab.waitForSelector("#helpClose");
	await tab.waitForSelector(`#notifyToggle[aria-label="${notifyChanging}"]`, { timeout: 5000 })
		.catch(() => fail("Help offered another notification prompt while Settings was waiting"));
	await tab.focus("#notifyToggle");
	await tab.keyboard.press("Enter");
	if (await tab.evaluate(() => Reflect.get(window, "__roomsNotifyRequests")) !== 1) {
		fail("Help asked twice for notification permission");
	}
	await tab.evaluate(() => {
		const answer: unknown = Reflect.get(window, "__roomsNotifyAnswer");
		if (typeof answer === "function") answer();
	});
	await tab.waitForSelector(`#notifyToggle[aria-label="${notifyToggle}"]`, { timeout: 5_000 })
		.catch(() => fail("the notification toggle stayed busy after its permission was answered"));
	await tab.waitForSelector("#notifyHint");
	await tab.click("#helpClose");
	await tab.waitForSelector("#helpTitle", { state: "hidden" });
	await tab.waitForSelector("#notifyHint");
}

/** Press Enter twice in the field `field` while the request its form sends is
 * held, and require the keyboard to stay in the field and the form to send
 * once. `submit` names the form's submit, busy while the request is held. The
 * caller holds the request before this and answers it after. */
export async function busyFieldKeepsKeyboard(tab: Page, field: string, submit: string): Promise<void> {
	await tab.evaluate((id) => {
		const form = document.getElementById(id)?.closest("form");
		if (form == null) throw new Error(`the field ${id} is in no form`);
		Reflect.set(window, "__roomsSubmits", 0);
		form.addEventListener("submit", () => {
			Reflect.set(window, "__roomsSubmits", Number(Reflect.get(window, "__roomsSubmits")) + 1);
		});
	}, field);
	const keyboard = () =>
		tab.evaluate(() => {
			const active = document.activeElement;
			return active == null ? "nothing" : active.id === "" ? active.tagName : active.id;
		});
	await tab.focus(`#${field}`);
	await tab.keyboard.press("Enter");
	await tab.waitForSelector(`${submit}[aria-disabled="true"]`, { timeout: 5_000 })
		.catch(() => fail(`Enter in ${field} did not send its form`));
	const held = await keyboard();
	if (held !== field) fail(`Enter in ${field}, whose form is sending, dropped the keyboard to ${held}`);
	if (await tab.locator(`#${field}[readonly]`).count() !== 1) fail(`${field} took typing while its form was sending`);
	await tab.keyboard.press("Enter");
	const again = await keyboard();
	if (again !== field) fail(`a second Enter in ${field}, whose form is sending, dropped the keyboard to ${again}`);
	const sent = await tab.evaluate(() => Reflect.get(window, "__roomsSubmits"));
	if (sent !== 1) fail(`two Enters in ${field} while its form was sending sent it ${sent} times`);
}
