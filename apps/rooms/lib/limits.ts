// The rules that apply a limit, and the few display choices the page shares
// with the Deno client. The limits themselves are generated from Rust into
// `application_data.ts`, and each one's reason is beside its Rust definition.

import { utf8ByteLengthUpTo } from "@glowcap/runtime/text";
import {
	MAX_ACCESS_LABEL_BYTES,
	MAX_ATTACHMENT_BYTES,
	MAX_FILE_NAME,
	MAX_MIME,
	MAX_NICK,
	ROOM_MENTIONS,
} from "./generated/application_data.ts";

/** A control character, or a direction character that reorders the text
 * around it. Letters of every script, combining marks, and the emoji joiners
 * are not among them, so an international or emoji name is untouched.
 *   \u0000-\u001F,\u007F-\u009F  C0/C1 controls, incl. ESC, newline, tab, DEL
 *   \u061C,\u200E,\u200F          Arabic letter, LTR, and RTL marks
 *   \u2028,\u2029                 line / paragraph separators
 *   \u202A-\u202E,\u2066-\u2069  bidi embeddings, overrides, isolates
 * The control characters are the subject, so matching them is intended. */
// deno-lint-ignore no-control-regex
const CONTROL_OR_DIRECTION = /[\u0000-\u001F\u007F-\u009F\u061C\u200E\u200F\u2028\u2029\u202A-\u202E\u2066-\u2069]/;
/** Every control or direction character. `replace` restarts a global
 * expression, so this one is shared. */
const EACH_CONTROL_OR_DIRECTION = new RegExp(CONTROL_OR_DIRECTION.source, "g");

/** `text` with each control or direction character turned to a space, the
 * way a title shows a line as plain text. Each such character is one UTF-16
 * unit, so an index into the result is an index into `text`. */
export function flattened(text: string): string {
	return text.replace(EACH_CONTROL_OR_DIRECTION, " ");
}

/** Why a room will not take a file described this way, or null when it will.
 *
 * Both sides ask: a sender so it fails before a byte moves, and the room
 * because it cannot trust a sender. A reader of a message or an archived
 * line asks too, and holds the same file rules without holding a session.
 *
 * A sentence names its file where the name is fit to show, because a message
 * may carry several and a reader looking at eight chips cannot act on a rule
 * stated in the abstract. */
export function attachmentRefusal(name: string, mime: string, size: number): string | null {
	if (name.length === 0) return "a file needs a name";
	if (name.length > MAX_FILE_NAME) {
		return `a file name may be at most ${MAX_FILE_NAME} characters, and this one is ${name.length}`;
	}
	// A reader sees the name beside the file and saves under it. A direction
	// override draws `photo` and `gpj.exe` as `photoexe.jpg`, so the refusal
	// does not repeat the name it refuses.
	if (CONTROL_OR_DIRECTION.test(name)) return "a file name may not contain control or text-direction characters";
	const shown = name.length > 60 ? name.slice(0, 57) + "…" : name;
	if (mime.length > MAX_MIME) return `"${shown}" declares a media type longer than ${MAX_MIME} characters`;
	if (!Number.isSafeInteger(size) || size < 0) return `"${shown}" declares a size that is not a file size`;
	if (size > MAX_ATTACHMENT_BYTES) {
		const cap = MAX_ATTACHMENT_BYTES / (1024 * 1024);
		return `a file may be at most ${cap} MB, and "${shown}" is ${(size / (1024 * 1024)).toFixed(1)} MB`;
	}
	return null;
}

/** Whether two nicknames are one name. Mirrors `same_nick` in
 * `rust/application/src/room/inbox.rs`: names with one lowercase form are one
 * name, so a member whose seat changed spelling is still one member. */
export function sameName(left: string, right: string): boolean {
	return left.toLowerCase() === right.toLowerCase();
}

/** Why this app will not answer to `nick`, or null when it will.
 *
 * A room grants a name, the directory registers one, and a member offers an
 * inbox to one. All three hand out or hold what somebody is called in front of
 * everyone else, so one answer keeps the three from describing one ceiling
 * differently. */
export function nickRefusal(nick: string): string | null {
	if (nick.length === 0) return "a name may not be empty";
	if (nick.length > MAX_NICK) return `a name may be at most ${MAX_NICK} characters`;
	// The room speaks under the sender name "room", and every client renders
	// that sender as the room's own voice: no avatar, no attribution, drawn as
	// a system banner, and exempt from ignoring because a system line is
	// nobody's to silence. A member granted the name would wear all of that.
	// Their lines would read as the room announcing things, and the app's
	// only abuse tool could not reach them. The check folds the name so the
	// reservation does not depend on which spelling a renderer compares.
	const folded = nick.toLowerCase();
	if (folded === "room") return `the name "room" is the room's own voice`;
	// The rest of the room-wide vocabulary addresses everyone at once. A member
	// wearing one of these words could never be addressed apart from the room:
	// a mention of their name reaches everybody, and a direct line or an
	// invitation toward them names a word instead of a person. Same folding as
	// "room".
	if (ROOM_MENTIONS.includes(folded)) return `the name "${nick}" addresses everyone in a room`;
	// A granted name flows unescaped into every client's display and, in the
	// terminal clients, straight to stdout. A control character in a name is
	// an ANSI escape injected into every reader's terminal (`rooms-chat`
	// prints `${from}: ${text}`), and a text-direction override makes one name
	// look like another. Refuse those categories.
	if (CONTROL_OR_DIRECTION.test(nick)) {
		return "a name may not contain control or text-direction characters";
	}
	return null;
}

/** What room-carried text spends on the wire: its UTF-8 bytes. */
export function lineCost(text: string): number {
	return utf8ByteLengthUpTo(text);
}

/** How many lines of one conversation this window keeps.
 *
 * Without a cap, a log grows with whatever arrives for as long as the tab is
 * open, and every new line copies the whole of it. How much a room says is the
 * room's choice, and a tab left open in a busy one would spend the afternoon
 * getting slower. What is kept is what a reader scrolls back through. This app
 * keeps nothing across a reload anyway, so the oldest line going is the
 * ordinary end of a line's life here.
 *
 * Lines that leave take what they were holding with them: a picture's object
 * URL, the capability its bytes come from, and the reference that governed one
 * of our own. */
export const MAX_SCROLLBACK = 2000;

/** What a reader who steps away without writing a reason is away for.
 *
 * Both the menu that sets a standing and the `/away` command use this word, so
 * the two mean the same thing. */
export const PLAIN_AWAY = "away";

/** How large a picture will load itself when it arrives.
 *
 * Pictures appear in a chat log without waiting behind a button, but the bytes
 * cross a session, and a reader scrolling past a photograph the size of a
 * video should not spend them without asking. Above this, the line reserves
 * the picture's shape and offers to load it. The client that decides and the
 * component that draws the offer share this constant so they agree. */
export const AUTO_IMAGE_BYTES = 2 * 1024 * 1024;

export function utf8Fits(text: string, maxBytes: number): boolean {
	return utf8ByteLengthUpTo(text, maxBytes) <= maxBytes;
}

/** Whether the session process will take `label` as an access label, which it
 * counts in UTF-8 bytes as Rust's `access_label_fits` does, and the browser
 * control refuses text with a lone surrogate. */
export function accessLabelFits(label: string): boolean {
	return label.isWellFormed() && utf8Fits(label, MAX_ACCESS_LABEL_BYTES);
}
