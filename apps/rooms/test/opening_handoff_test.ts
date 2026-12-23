// Setup hands over once the opening mark has played through, and a crash card
// does not wait for it. The mark needs a graphics device, so a stand-in plays.
/// <reference lib="dom" />
import "./support/match_media.ts";
import { assertEquals } from "./assert.ts";

const { handOffNow, handOffOnceAssembled, startOpeningMark } = await import("../web/ui/boot.ts");

type Mark = Awaited<ReturnType<typeof import("../../../ui/mark/live.ts").start>>;

async function opened(run: (page: { state: () => string | undefined; inert: () => boolean }) => Promise<void>) {
	const held = Object.getOwnPropertyDescriptor(globalThis, "document");
	const root = { dataset: {} as DOMStringMap };
	const under = { inert: false };
	Object.defineProperty(globalThis, "document", {
		configurable: true,
		value: {
			documentElement: root,
			querySelector: () => ({ isConnected: true }),
			getElementById: (id: string) => id === "root" ? under : null,
		},
	});
	try {
		await run({ state: () => root.dataset.boot, inert: () => under.inert });
	} finally {
		if (held == null) Reflect.deleteProperty(globalThis, "document");
		else Object.defineProperty(globalThis, "document", held);
	}
}
const settle = () => new Promise((done) => setTimeout(done, 0));

Deno.test("setup waits out of reach until the mark has played through, and a crash card does not", async () => {
	for (const crash of [false, true]) {
		await opened(async ({ state, inert }) => {
			const assembled = Promise.withResolvers<void>();
			let stopped = 0;
			const mark = { assembled: assembled.promise, stop: () => void stopped++ } as unknown as Mark;
			startOpeningMark(() => Promise.resolve({ start: () => Promise.resolve(mark) }));
			handOffOnceAssembled();
			await settle();
			assertEquals([state() === "done", inert(), stopped], [false, true, 0]);
			if (crash) handOffNow();
			else assembled.resolve();
			await settle();
			assertEquals([state(), inert(), stopped], ["done", false, 1]);
		});
	}
});

Deno.test("a mark that never arrives holds setup only so long", async () => {
	await opened(async ({ state, inert }) => {
		const real = globalThis.setTimeout;
		const waits: { run: () => void; ms: number }[] = [];
		startOpeningMark(() => new Promise(() => {}));
		Object.assign(globalThis, {
			setTimeout: (run: () => void, ms: number) => {
				waits.push({ run, ms });
				return 0;
			},
		});
		try {
			handOffOnceAssembled();
		} finally {
			Object.assign(globalThis, { setTimeout: real });
		}
		await settle();
		assertEquals([state() === "done", inert(), waits.length], [false, true, 1]);
		waits[0]?.run();
		await settle();
		assertEquals([state(), inert()], ["done", false]);
	});
});
