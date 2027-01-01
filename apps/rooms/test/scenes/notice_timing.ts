// How long a notice stays: its own time from its last raise, and not while the
// pointer or the keyboard is on it.
import type { Page } from "playwright";
import type { NoticesPage } from "./notices_fixture.tsx";
import { fail } from "../support/fail.ts";

declare const notices: NoticesPage;

/** Let `ms` pass in `steps`, with a drawn frame between them. Leaving starts a
 * timer of its own once the page has drawn it. */
export async function timePasses(page: Page, ms: number, steps: number): Promise<void> {
	for (let step = 0; step < steps; step++) {
		await page.clock.runFor(ms / steps);
		await page.evaluate(() =>
			new Promise<void>((drawn) => {
				const { port1, port2 } = new MessageChannel();
				port1.onmessage = () => drawn();
				port2.postMessage(null);
			})
		);
	}
}

/** Drives notices on a page where none stands. A failure this short stands for
 * seven seconds. */
export async function noticeTiming(page: Page): Promise<void> {
	const notice = page.locator(".toast");
	const raise = (text: string) => page.evaluate((text) => notices.raise(text), text);
	const pass = (seconds: number) => timePasses(page, seconds * 1000, seconds);
	const away = () => page.mouse.move(1200, 700);
	const stays = async (why: string) => {
		if (await notice.count() !== 1) fail(`a notice left ${why}`);
	};
	const leaves = async (why: string) => {
		await pass(9);
		await notice.waitFor({ state: "detached" }).catch(() => fail(`a notice stayed ${why}`));
	};
	const long = "The route broke. ".repeat(30);

	for (const text of ["Under the pointer.", "Under the pointer, then raised again."]) {
		await raise(text);
		await notice.hover();
		if (text.includes("again")) await raise(text);
		await pass(20);
		await stays("from under the pointer");
		await away();
		await leaves("once the pointer left it");
	}
	for (const text of ["Under the keyboard.", "Under the keyboard, then raised again."]) {
		await raise(text);
		await notice.locator(".toast-dismiss").focus();
		if (text.includes("again")) await raise(text);
		await pass(20);
		await stays("from under the keyboard");
		await page.evaluate(() => (document.activeElement as HTMLElement).blur());
		await leaves("once the keyboard left it");
	}
	// A dialog that goes with the pointer on it sends the notice no leave, only
	// what the pointer meets next.
	await raise("Left without a leave.");
	await notice.hover();
	await pass(9);
	await stays("from under the pointer");
	await page.evaluate(() => document.body.dispatchEvent(new PointerEvent("pointerover", { bubbles: true })));
	await leaves("though the pointer met something else");
	await away();

	// Raised again, it is drawn again and gets its whole time.
	for (const text of ["Raised twice.", long]) {
		await raise(text);
		await pass(5);
		const drawn = await notice.locator(".toast-text .said-clamp, p.toast-text").elementHandle();
		await raise(text);
		await pass(5);
		await stays("before the time its second raise gave it");
		if (await drawn?.evaluate((node) => node.isConnected)) fail("a notice raised again was not drawn again");
		await pass(20);
		await leaves("after its second raise");
	}
}
