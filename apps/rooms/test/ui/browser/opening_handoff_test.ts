// Setup is drawn once the opening mark has played through, or after a limit when
// the mark never arrives. The mark needs a graphics device, so a stand-in plays.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { assertEquals } from "../../support/assert.ts";

const { markAssembled, startOpeningMark } = await import("../../../web/ui/browser/opening_screen.ts");
type Mark = Awaited<ReturnType<typeof import("../../../../../ui/mark/live.ts").start>>;

const settle = () => new Promise((done) => setTimeout(done, 0));

/** Start a mark, then report whether the wait on it is over. */
function waitOn(start: () => Promise<Mark>): () => boolean {
	const held = Object.getOwnPropertyDescriptor(globalThis, "document");
	Object.defineProperty(globalThis, "document", {
		configurable: true,
		value: { documentElement: { dataset: {} }, querySelector: () => ({ isConnected: true }) },
	});
	startOpeningMark(() => Promise.resolve({ start }));
	let over = false;
	void markAssembled().then(() => {
		over = true;
		if (held == null) Reflect.deleteProperty(globalThis, "document");
		else Object.defineProperty(globalThis, "document", held);
	});
	return () => over;
}

Deno.test("setup waits for the mark to play through, and for no mark where there is none", async () => {
	const assembled = Promise.withResolvers<void>();
	const over = waitOn(() => Promise.resolve({ assembled: assembled.promise, stop() {} } as unknown as Mark));
	await settle();
	assertEquals(over(), false);
	assembled.resolve();
	await settle();
	assertEquals(over(), true);
	const none = waitOn(() => Promise.resolve(null));
	await settle();
	assertEquals(none(), true);
});

Deno.test("a mark that never arrives holds setup only so long", async () => {
	const real = globalThis.setTimeout;
	const waits: (() => void)[] = [];
	Object.assign(globalThis, { setTimeout: (run: () => void) => waits.push(run) });
	let over: () => boolean;
	try {
		over = waitOn(() => new Promise(() => {}));
	} finally {
		Object.assign(globalThis, { setTimeout: real });
	}
	await settle();
	assertEquals([over(), waits.length], [false, 1]);
	waits[0]?.();
	await settle();
	assertEquals(over(), true);
});
