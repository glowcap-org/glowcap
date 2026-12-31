// Where an opened card starts from when its shape changes, so the change is
// seen from where the card stood and never jumps.
import { assertEquals } from "../../support/assert.ts";
import { startOffset } from "../../../web/ui/live/card_shape.ts";

Deno.test("a card that changes shape starts where it stood", () => {
	const wide = { top: 40, width: 760, height: 600 };
	const words = { top: 300, width: 400, height: 120 };
	// Drawn at the old height about its new middle, a centered card's top is at
	// 60, and the old one was at 40.
	assertEquals(startOffset(wide, words, true), -20);
	assertEquals(startOffset(wide, words, false), -260, "one that hangs from its top moves by its top");
	assertEquals(startOffset(words, { ...words }, true), 0);
	assertEquals(startOffset(words, { ...words }, false), 0);
});
