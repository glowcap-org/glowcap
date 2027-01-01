// The bytes a reader's keys and pastes send a command's terminal, and how
// typing waits for the call before it.
import { MAX_CALL_BYTES } from "../../../../lib/generated/application_data.ts";
import { keyBytes, type KeyPress, textBytes } from "../../../../web/ui/live/terminal/keys.ts";
import { cutCall, typist } from "../../../../web/ui/live/terminal/typing.ts";
import { assertEquals } from "../../../support/assert.ts";

function press(key: string, held: Partial<KeyPress> = {}): KeyPress {
	return {
		key,
		ctrlKey: false,
		altKey: false,
		shiftKey: false,
		metaKey: false,
		altGraph: false,
		isComposing: false,
		...held,
	};
}

Deno.test("a key sends what a terminal emulator sends for it", () => {
	for (
		const [key, sent] of [
			["a", "a"],
			["é", "é"],
			["Enter", "\r"],
			["Backspace", "\x7f"],
			["ArrowUp", "\x1b[A"],
			["ArrowLeft", "\x1b[D"],
			["Home", "\x1b[H"],
			["Delete", "\x1b[3~"],
			["PageDown", "\x1b[6~"],
		]
	) {
		assertEquals(keyBytes(press(key)), sent, key);
	}
	assertEquals(keyBytes(press("d", { ctrlKey: true })), "\x04");
	assertEquals(keyBytes(press("D", { ctrlKey: true })), "\x04", "Shift changes no control character");
	assertEquals(keyBytes(press("[", { ctrlKey: true })), "\x1b");
	assertEquals(keyBytes(press("c", { ctrlKey: true })), "\x03", "a command reading keys itself takes Ctrl+C");
	assertEquals(keyBytes(press(" ", { ctrlKey: true })), "\0");
	assertEquals(keyBytes(press("_", { ctrlKey: true })), "\x1f");
	assertEquals(keyBytes(press("Backspace", { ctrlKey: true })), "\b");
	assertEquals(keyBytes(press("b", { altKey: true })), "\x1bb", "Alt sends Escape first");
	assertEquals(keyBytes(press("Backspace", { altKey: true })), "\x1b\x7f");
});

Deno.test("a cursor or editing key carries its modifiers as xterm numbers them", () => {
	for (
		const [key, held, sent] of [
			["ArrowLeft", { ctrlKey: true }, "\x1b[1;5D"],
			["ArrowRight", { altKey: true }, "\x1b[1;3C"],
			["ArrowUp", { shiftKey: true }, "\x1b[1;2A"],
			["End", { ctrlKey: true, shiftKey: true }, "\x1b[1;6F"],
			["Delete", { ctrlKey: true }, "\x1b[3;5~"],
			["PageUp", { shiftKey: true, altKey: true }, "\x1b[5;4~"],
		] as const
	) {
		assertEquals(keyBytes(press(key, held)), sent, `${key} ${JSON.stringify(held)}`);
	}
	assertEquals(
		keyBytes(press("ArrowLeft", { ctrlKey: true, altKey: true, altGraph: true })),
		"\x1b[D",
		"AltGr holds no modifier",
	);
});

Deno.test("a character the layout makes with a modifier is sent as the character", () => {
	const altGr = { ctrlKey: true, altKey: true, altGraph: true };
	assertEquals(keyBytes(press("@", altGr)), "@", "AltGr reported as Ctrl and Alt");
	assertEquals(keyBytes(press("\\", altGr)), "\\");
	assertEquals(keyBytes(press("∫", { altKey: true })), "∫", "a Mac's Option");
	assertEquals(keyBytes(press("a", { ctrlKey: true, altKey: true })), "\x1b\x01", "Ctrl and Alt without AltGr");
});

Deno.test("the page keeps Tab, Escape, paste, the system's keys, and a composition", () => {
	for (
		const kept of [
			press("Tab"),
			press("Escape"),
			press("Shift"),
			press("F5"),
			press("v", { ctrlKey: true }),
			press("a", { metaKey: true }),
			press("a", { isComposing: true }),
			press("Process"),
			press("Unidentified"),
		]
	) {
		assertEquals(keyBytes(kept), null, JSON.stringify(kept));
	}
});

Deno.test("pasted or composed text ends each line as Enter does", () => {
	assertEquals(textBytes("one\ntwo\r\nthree"), "one\rtwo\rthree");
});

Deno.test("a call carries at most its bound, cut between characters", () => {
	const ascii = "a".repeat(MAX_CALL_BYTES + 3);
	assertEquals(cutCall(ascii).map((part) => part.length), [MAX_CALL_BYTES, 3]);
	const straddling = "a".repeat(MAX_CALL_BYTES - 1) + "é";
	assertEquals(cutCall(straddling), ["a".repeat(MAX_CALL_BYTES - 1), "é"]);
	assertEquals(cutCall("😀".repeat(MAX_CALL_BYTES / 4 + 1))[1], "😀");
});

/** A press whose calls settle when the test says, refused or not. */
function held() {
	const calls: string[] = [];
	const answers: ((why: string) => void)[] = [];
	const shown = {
		why: "",
		// As a control's press does, a call clears the last refusal.
		run(body: string): Promise<void> {
			shown.why = "";
			calls.push(body);
			return new Promise((settled) =>
				answers.push((why) => {
					shown.why = why;
					settled();
				})
			);
		},
	};
	const answer = async (why = "") => {
		answers.shift()?.(why);
		await Promise.resolve();
		await Promise.resolve();
	};
	return { shown, calls, answer };
}

Deno.test("keys typed while a call is out go together in the next one", async () => {
	const { shown, calls, answer } = held();
	const type = typist(shown);
	type("l");
	type("s");
	type("\r");
	assertEquals(calls, ["l"]);
	await answer();
	assertEquals(calls, ["l", "s\r"]);
	await answer();
	type("x");
	assertEquals(calls, ["l", "s\r", "x"], "typing after every call settled sends at once");
});

Deno.test("a refused call drops what waited behind it", async () => {
	const { shown, calls, answer } = held();
	const type = typist(shown);
	type("a");
	type("b");
	await answer("full");
	await answer();
	assertEquals(calls, ["a"]);
	type("c");
	assertEquals(calls, ["a", "c"]);
});
