// The trouble journal's console line: a new entry writes one warning, and a
// repeat of the newest entry folds into its count without another.

/// <reference lib="dom" />

import "../support/match_media.ts";
import { assertEquals } from "../assert.ts";

const store = await import("../../web/ui/store.ts");

Deno.test("trouble: a new entry writes one console warning and a repeat writes none", () => {
	const warned: unknown[][] = [];
	const warn = console.warn;
	console.warn = (...said: unknown[]) => void warned.push(said);
	try {
		const projection = new store.PageProjection();
		store.noteTrouble(projection, "Read a result", "refused effect-result: unknown effect");
		store.noteTrouble(projection, "Read a result", "refused effect-result: unknown effect");
		store.noteTrouble(projection, "Leave a room", "the room is gone");
		assertEquals(warned, [
			["rooms: trouble: Read a result: refused effect-result: unknown effect"],
			["rooms: trouble: Leave a room: the room is gone"],
		]);
		assertEquals(projection.get().trouble.map((row) => row.count), [1, 2]);
	} finally {
		console.warn = warn;
	}
});
