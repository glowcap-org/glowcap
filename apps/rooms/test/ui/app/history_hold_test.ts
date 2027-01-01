// Back and Forward held for a question, however fast they are pressed. History
// here moves like a browser's: each step waits its turn behind the ones asked
// for before it, and the page hears of it after it has happened.
/// <reference lib="dom" />

import { assertEquals } from "../../support/assert.ts";
import { replacing } from "../../support/page_globals.ts";
import { holdHistory } from "../../../web/ui/app/history_hold.ts";

/** Longer than history is left still before it is moved. */
const SETTLED_MS = 90;
const later = (ms: number) => new Promise((done) => setTimeout(done, ms));

/** A page standing on the third of five entries, over words a move would drop. */
function standing(stepMs: number) {
	let at = 2;
	let steps = Promise.resolve();
	const go = (by: number) => {
		steps = steps.then(() => later(stepMs)).then(() => {
			if (at + by < 0 || at + by > 4 || by === 0) return;
			at += by;
			let stopped = false;
			const event = { stopImmediatePropagation: () => void (stopped = true) } as Event;
			for (const on of heard) if (!stopped) on(event);
		});
	};
	const globals = [
		replacing(globalThis, "history", {
			get state() {
				return { idx: at };
			},
			go,
		}),
	];
	// The window calls its listeners in the order they came, so the router's
	// hears only what the hold ahead of it lets by.
	const heard: Array<(event: Event) => void> = [];
	globals.push(replacing(globalThis, "addEventListener", (_: string, on: (event: Event) => void) => heard.push(on)));
	const page = { shows: 2, typed: true, asked: 0, recalled: 0, step: () => {} };
	const arrived = holdHistory({
		holds: () => at !== page.shows && page.typed,
		ask: (step) => {
			page.asked++;
			page.step = step;
		},
		recall: () => void page.recalled++,
	});
	arrived();
	page.recalled = 0;
	// The router, which shows whatever entry it hears of.
	const router = () => {
		page.shows = at;
		arrived();
	};
	heard.push(router);
	return {
		page,
		corrected: arrived,
		go,
		where: () => ({ address: at, shows: page.shows }),
		[Symbol.dispose]() {
			for (const one of globals) one[Symbol.dispose]();
		},
	};
}

for (const [name, gap, stepMs] of [["one task", 0, 0], ["a moment", 20, 5], ["the way back", 60, 25]] as const) {
	Deno.test(`two Backs ${name} apart keep the address with the page, and take one step once answered`, async () => {
		using f = standing(stepMs);
		f.go(-1);
		if (gap > 0) await later(gap);
		f.go(-1);
		await later(3 * SETTLED_MS);
		assertEquals(f.where(), { address: 2, shows: 2 }, "staying is where the reader was");
		if (f.page.asked === 0) throw new Error("nothing asked");
		f.page.typed = false;
		f.page.step();
		await later(2 * SETTLED_MS);
		assertEquals(f.where(), { address: 1, shows: 1 }, "the page takes the one step it asked about");
	});
}

Deno.test("an answer that comes before the address is back still takes the step", async () => {
	for (const wait of [0, 55]) {
		using f = standing(20);
		f.go(-1);
		await later(25 + wait);
		f.page.typed = false;
		f.page.step();
		await later(3 * SETTLED_MS);
		assertEquals(f.where(), { address: 1, shows: 1 });
	}
});

Deno.test("correcting the address of the page asked about leaves its question up", async () => {
	using f = standing(0);
	f.go(-1);
	await later(SETTLED_MS);
	f.corrected();
	assertEquals(f.page.recalled, 0);
	f.page.typed = false;
	f.page.step();
	await later(SETTLED_MS);
	assertEquals(f.where(), { address: 1, shows: 1 });
});

Deno.test("Back asks again after staying, and goes unasked with nothing typed", async () => {
	using f = standing(0);
	for (const asked of [1, 2]) {
		f.go(-1);
		await later(SETTLED_MS);
		assertEquals([f.page.asked, f.where().address], [asked, 2]);
	}
	f.page.typed = false;
	f.go(1);
	await later(SETTLED_MS);
	assertEquals([f.page.asked, f.page.recalled], [2, 1], "arriving takes the question back");
	assertEquals(f.where(), { address: 3, shows: 3 });
	f.page.typed = true;
	f.go(-1);
	await later(SETTLED_MS);
	assertEquals(f.where(), { address: 3, shows: 3 }, "and the page is held where it arrived");
});
