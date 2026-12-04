// The bytes a key sends a command's terminal, as an xterm-compatible terminal
// emulator sends them. Tab and Escape stay the page's, so focus can always
// leave the terminal and the card still closes. Ctrl+V stays the browser's
// paste. A key with Meta held is the system's. A character the layout makes
// with a modifier, through AltGr or a Mac's Option, is sent as the character.
// The page does not know whether the command asked for application cursor
// keys, so arrows always send their ordinary form, which line editors and
// full-screen programs both read.

/** What a key press says, as a keyboard event carries it. */
export interface KeyPress {
	readonly key: string;
	readonly ctrlKey: boolean;
	readonly altKey: boolean;
	readonly shiftKey: boolean;
	readonly metaKey: boolean;
	/** AltGr is held, which some systems also report as Ctrl and Alt. */
	readonly altGraph: boolean;
	/** The press is part of a composition an input method has not ended. */
	readonly isComposing: boolean;
}

const ESC = "\x1b";

/** How a named key is sent: the final of a cursor sequence, the number of an
 * editing sequence that ends in `~`, or bytes of its own. */
type Named = { readonly cursor: string } | { readonly editing: number } | { readonly bytes: string };

const NAMED: Readonly<Record<string, Named>> = {
	Enter: { bytes: "\r" },
	Backspace: { bytes: "\x7f" },
	ArrowUp: { cursor: "A" },
	ArrowDown: { cursor: "B" },
	ArrowRight: { cursor: "C" },
	ArrowLeft: { cursor: "D" },
	Home: { cursor: "H" },
	End: { cursor: "F" },
	Insert: { editing: 2 },
	Delete: { editing: 3 },
	PageUp: { editing: 5 },
	PageDown: { editing: 6 },
};

/** The bytes `named` sends with Shift, Alt, and Ctrl as given. A cursor or
 * editing key carries its modifiers as xterm numbers them. */
function namedBytes(named: Named, shift: boolean, alt: boolean, ctrl: boolean): string {
	if ("bytes" in named) {
		const bytes = ctrl && named.bytes === "\x7f" ? "\b" : named.bytes;
		return alt ? ESC + bytes : bytes;
	}
	const held = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0);
	if ("cursor" in named) return held === 1 ? `${ESC}[${named.cursor}` : `${ESC}[1;${held}${named.cursor}`;
	return held === 1 ? `${ESC}[${named.editing}~` : `${ESC}[${named.editing};${held}~`;
}

/** The control character Ctrl and `key` make, or null when they make none
 * the terminal takes from this page. */
function control(key: string): string | null {
	if (key === " ") return "\0";
	if (key === "?") return "\x7f";
	const upper = key.toUpperCase();
	if (upper === "V" || !/^[A-Z@[\\\]^_]$/.test(upper)) return null;
	return String.fromCharCode(upper.charCodeAt(0) & 0x1f);
}

/** The bytes `press` sends, or null when the page keeps the key. */
export function keyBytes(press: KeyPress): string | null {
	const { key, altGraph } = press;
	if (press.metaKey || press.isComposing) return null;
	// AltGr reported as Ctrl and Alt holds neither.
	const ctrl = press.ctrlKey && !altGraph;
	const alt = press.altKey && !altGraph;
	const named = NAMED[key];
	if (named != null) return namedBytes(named, press.shiftKey, alt, ctrl);
	if ([...key].length !== 1) return null;
	const sent = ctrl ? control(key) : key;
	if (sent == null) return null;
	// Alt prefixes Escape, as a terminal's Meta does, only to a key the layout
	// left as it is. Option on a Mac makes a character of its own instead.
	return alt && key.charCodeAt(0) < 0x80 ? ESC + sent : sent;
}

/** What text sends, from a paste or an input method: each line ended as
 * Enter ends one. */
export function textBytes(text: string): string {
	return text.replace(/\r?\n/g, "\r");
}
