// Words given back into the box the person is typing in leave their caret
// where it was, so what they type next stays in their own message and the
// words given back keep their mark.
import { assertEquals } from "../../assert.ts";
import { composerWordsPlaced } from "../../../lib/text/controls.ts";
import { type SelectionBox, SelectionKeeper } from "../../../web/ui/composer/kept_selection.ts";
import { fixture, store } from "./fixture.ts";
import { givenBack } from "./give_back.ts";

/** A message box as a browser keeps it: setting its text puts the caret at
 * the end. */
class Box implements SelectionBox {
	#value = "";
	selectionStart = 0;
	selectionEnd = 0;
	selectionDirection: SelectionBox["selectionDirection"] = "none";
	get value(): string {
		return this.#value;
	}
	set value(text: string) {
		this.#value = text;
		this.selectionStart = this.selectionEnd = text.length;
	}
	setSelectionRange(start: number | null, end: number | null, direction?: SelectionBox["selectionDirection"]) {
		this.selectionStart = start ?? 0;
		this.selectionEnd = end ?? 0;
		this.selectionDirection = direction ?? "none";
	}
	/** Type `key` at the caret, as a keystroke does. */
	type(key: string): string {
		const at = this.selectionStart;
		const text = this.#value.slice(0, at) + key + this.#value.slice(this.selectionEnd);
		this.#value = text;
		this.selectionStart = this.selectionEnd = at + key.length;
		return text;
	}
}

Deno.test("words given back into a focused box keep the caret, and a keystroke lands where the person left it", () => {
	const f = fixture();
	try {
		const box = new Box();
		const keeper = new SelectionKeeper();
		f.actions.setDraft("hello world");
		box.value = "hello world";
		box.setSelectionRange(5, 5);
		keeper.note(box);
		givenBack(f, "");
		box.value = store.activeDraft(f.page.projection).text;
		keeper.changed(box, true);
		assertEquals([box.value, box.selectionStart, box.selectionEnd], ["hello world\n\nwords kept", 5, 5]);
		const typed = box.type(",");
		keeper.own(typed);
		f.actions.setDraft(typed);
		keeper.changed(box, true);
		assertEquals(store.activeDraft(f.page.projection).text, "hello, world\n\nwords kept");
		const notice = composerWordsPlaced([{ kind: "unsent", words: true, files: false, lost: 0 }], true);
		assertEquals(f.notice(), [notice], "the words given back keep their mark");
	} finally {
		f.close();
	}
});

Deno.test("a box the person is not in, or text they changed themselves, keeps the selection the browser gives", () => {
	const box = new Box();
	const keeper = new SelectionKeeper();
	box.value = "hello";
	box.setSelectionRange(2, 2);
	keeper.note(box);
	box.value = "hello\n\nwords kept";
	keeper.changed(box, false);
	assertEquals(box.selectionStart, box.value.length, "an unfocused box");
	box.setSelectionRange(2, 2);
	keeper.note(box);
	keeper.own("hello there");
	box.value = "hello there";
	keeper.changed(box, true);
	assertEquals(box.selectionStart, box.value.length, "the person's own change");
});
