/// <reference lib="dom" />
// A browser proof's phases under one deadline. A timeout names the phase it
// interrupted and how long each finished phase took, and a failed phase prints
// the state of every open page.
import type { Browser } from "playwright";
import { fail } from "./fail.ts";

const seconds = (since: number) => ((performance.now() - since) / 1000).toFixed(1);

/** `browser` answers the running browser, or null before it starts. */
export function phasesWithin(scenario: string, limitSeconds: number, browser: () => Browser | null) {
	const finished: string[] = [];
	let running = "startup";
	// A throw from a timer does not reach the proof's `finally`, so
	// `children.ts` reaps the servers when it answers the uncaught error.
	const deadline = setTimeout(
		() =>
			fail(
				`${scenario} scenario timed out after ${limitSeconds}s in ${running}; finished: ${
					finished.join(", ") || "none"
				}`,
			),
		limitSeconds * 1000,
	);
	async function phase<T>(name: string, work: () => Promise<T>): Promise<T> {
		running = name;
		const at = performance.now();
		let result: T;
		try {
			result = await work();
		} catch (error) {
			for (const context of browser()?.contexts() ?? []) {
				for (const page of context.pages()) {
					const state = await page.evaluate(() => ({
						url: location.href,
						room: document.getElementById("roomName")?.textContent,
						members: document.getElementById("members")?.textContent,
						standing: document.getElementById("standingBtn")?.textContent,
						roomStanding: document.getElementById("roomStanding")?.parentElement?.textContent,
						toasts: document.getElementById("toasts")?.textContent,
						notices: (globalThis as { proofNotices?: string[] }).proofNotices,
						rooms: document.getElementById("roomList")?.textContent,
						input: (document.getElementById("newRoomInput") as HTMLInputElement | null)?.value,
						composer: (() => {
							const line = document.getElementById("line") as HTMLTextAreaElement | null;
							// The bar's text carries a send refusal and its cooldown.
							const bar = document.querySelector(".composer")?.textContent?.slice(0, 500);
							return line == null
								? null
								: { value: line.value, sendable: line.matches("[data-sendable] #line"), bar };
						})(),
						// The join card carries a refused or still-running join's own words.
						join: document.getElementById("joinScreen")?.textContent?.slice(0, 1000),
						log: document.getElementById("log")?.textContent?.slice(-4000),
					})).catch(() => ({ url: page.url(), unavailable: true }));
					console.error(`PAGE-STATE ${name}: ${JSON.stringify(state)}`);
				}
			}
			throw error;
		}
		finished.push(`${name} ${seconds(at)}s`);
		return result;
	}
	return { phase, end: () => clearTimeout(deadline), finished: () => finished.join(", ") };
}
