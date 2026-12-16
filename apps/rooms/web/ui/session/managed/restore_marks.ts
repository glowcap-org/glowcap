// The words the page gave back into each draft the session keeps, one mark per
// change that gave them back: the change, what kind of words they are, the
// length and digest of exactly those words, and how many files came with them.
// Each change's words fill the draft, or follow what it held after a blank
// line. The browser's storage keeps the marks for every tab and across a
// reload, which brings the words back from the session without them, under
// the workspace whose session keeps the draft. Each read comes from this tab's
// copy, which a write in another tab refreshes through the browser's `storage`
// event.
import { localArea, type PageStorage } from "../../page_storage.ts";

const FNV_OFFSET = 0xcbf29ce484222325n;
const FNV_PRIME = 0x100000001b3n;
const U64 = 0xffffffffffffffffn;

/** A digest of `text` (64-bit FNV-1a over its UTF-16 code units), so a mark
 * recognizes the words it gave back without storing them. It needs no key:
 * whoever can read the mark can read this origin's Rooms workspace beside it,
 * which reaches the session that holds the draft itself, and deleting this
 * browser's Rooms data takes both. */
function digest(text: string): string {
	let hash = FNV_OFFSET;
	for (let i = 0; i < text.length; i++) hash = ((hash ^ BigInt(text.charCodeAt(i))) * FNV_PRIME) & U64;
	return hash.toString(16);
}

/** Hear the key of each change another tab makes to the browser's storage,
 * null when it cleared all of it, until the returned stop. */
export type StorageChanges = (heard: (key: string | null) => void) => () => void;

/** The browser's `storage` event, which a change made in another tab fires. */
const storageEvents: StorageChanges = (heard) => {
	const listener = (event: Event) => {
		if (!("key" in event)) return;
		const { key } = event;
		if (key == null || typeof key === "string") heard(key ?? null);
	};
	globalThis.addEventListener("storage", listener);
	return () => globalThis.removeEventListener("storage", listener);
};

/** What words given back are: those of a send that may not have gone out, as
 * it sent them (`uncertain`), those of a send that never went out, as it sent
 * them (`unsent`), those of a send that failed before it went out, as they
 * were typed (`typed`), or those of an edit whose message is gone (`edit`). */
export type ReturnedKind = "uncertain" | "unsent" | "typed" | "edit";

/** Whether words of `kind` go again exactly as their send sent them. */
export function asSent(kind: ReturnedKind): boolean {
	return kind === "uncertain" || kind === "unsent";
}

/** Words, and a count of files, the change `operation` gave back into a draft. */
export interface Given {
	readonly operation: string;
	readonly kind: ReturnedKind;
	readonly words: string;
	readonly files: number;
}

/** The mark of what `Given` gave back: its words by `length` and `digest`. */
export interface Mark {
	readonly operation: string;
	readonly kind: ReturnedKind;
	readonly length: number;
	readonly digest: string;
	readonly files: number;
}

/** A mark whose words a draft holds, and whether a message the person wrote
 * comes before every word given back there (`followed`). */
export interface Placed {
	readonly mark: Mark;
	readonly followed: boolean;
}

const NONE: readonly Mark[] = Object.freeze([]);

function readMark(value: unknown): Mark | undefined {
	if (value == null || typeof value !== "object") return;
	const held: Record<string, unknown> = { ...value };
	const { operation, kind, length, digest, files } = held;
	if (
		typeof operation === "string" &&
		(kind === "uncertain" || kind === "unsent" || kind === "typed" || kind === "edit") &&
		typeof length === "number" && Number.isSafeInteger(length) && length >= 0 && typeof digest === "string" &&
		typeof files === "number" && Number.isSafeInteger(files) && files >= 0
	) {
		return { operation, kind, length, digest, files };
	}
}

function readMarks(value: string | null): readonly Mark[] {
	if (value == null) return NONE;
	try {
		const parsed: unknown = JSON.parse(value);
		if (!Array.isArray(parsed)) return NONE;
		const marks = parsed.map(readMark).filter((mark) => mark != null);
		return marks.length === 0 ? NONE : marks;
	} catch {
		// tolerant: a value this page cannot read marks nothing.
		return NONE;
	}
}

/** Where each of `marks`' words stand in `text`, by mark: the index each
 * starts at, at the start or after a blank line, and ending the text or a
 * blank line before more. Later marks take the later places, so words given
 * back twice stand twice. Words of no length (a change of files alone) stand
 * at the end. A mark whose words `text` no longer holds has no place. */
function places(marks: readonly Mark[], text: string): Map<Mark, number> {
	const starts = [0];
	for (let at = text.indexOf("\n\n"); at !== -1; at = text.indexOf("\n\n", at + 1)) starts.push(at + 2);
	const taken = new Set<number>();
	const placed = new Map<Mark, number>();
	for (const mark of [...marks].reverse()) {
		if (mark.length === 0) {
			placed.set(mark, text.length);
			continue;
		}
		for (let i = starts.length - 1; i >= 0; i--) {
			const start = starts[i];
			const end = start + mark.length;
			if (taken.has(start) || end > text.length) continue;
			if (end !== text.length && text.slice(end, end + 2) !== "\n\n") continue;
			if (digest(text.slice(start, end)) !== mark.digest) continue;
			taken.add(start);
			placed.set(mark, start);
			break;
		}
	}
	return placed;
}

/** `text` without the `length` code units at `start` and the blank line that
 * joins them to the rest. */
function cut(text: string, start: number, length: number): string {
	if (length === 0) return text;
	if (start > 0) return text.slice(0, start - 2) + text.slice(start + length);
	return start + length === text.length ? "" : text.slice(length + 2);
}

/** Where the page keeps, for every tab, the words it gave back into the
 * drafts of a workspace's session. */
const RESTORED = "rooms.restored-draft.";

/** The start of every key that keeps the marks of words given back into the
 * drafts of workspace `id`'s session, which the draft's own key follows. */
export function restoredMarksOf(id: string): string {
	return `${RESTORED}${id}.`;
}

export class RestoreMarks {
	readonly #storage: PageStorage;
	/** Where the marks of this workspace's drafts are kept. */
	readonly #prefix: string;
	/** This tab's copy of every draft's marks, oldest first. */
	readonly #marks = new Map<string, readonly Mark[]>();
	readonly #listeners = new Set<() => void>();
	readonly #stop: () => void;
	/** The marks of the drafts the session of `workspace` keeps. Marks of
	 * another workspace's drafts are never read here. */
	constructor(
		workspace: string,
		storage: PageStorage = localArea,
		changes: StorageChanges = storageEvents,
	) {
		this.#storage = storage;
		this.#prefix = restoredMarksOf(workspace);
		this.#reread();
		this.#stop = changes((key) => {
			if (key == null) this.#reread();
			else if (key.startsWith(this.#prefix)) this.#readOne(key.slice(this.#prefix.length));
			else return;
			this.#changed();
		});
	}
	#reread(): void {
		this.#marks.clear();
		for (const key of this.#storage.keys()) {
			if (key.startsWith(this.#prefix)) this.#readOne(key.slice(this.#prefix.length));
		}
	}
	#readOne(id: string): void {
		const marks = readMarks(this.#storage.read(this.#prefix + id));
		if (marks.length === 0) this.#marks.delete(id);
		else this.#marks.set(id, marks);
	}
	#changed(): void {
		for (const listener of [...this.#listeners]) listener();
	}
	/** Hear each change to any mark, in this tab or another, until the
	 * returned stop. */
	readonly subscribe = (listener: () => void): () => void => {
		this.#listeners.add(listener);
		return () => this.#listeners.delete(listener);
	};
	/** Mark what `given` gave back into the draft `id`, after the words other
	 * changes gave back there, in place of any earlier mark of its change. Files
	 * given back alone, by the window that holds them, keep the mark another
	 * window made of the same change's words. The marks are read again first,
	 * so a mark another tab just made stays. */
	add(id: string, given: Given): void {
		const { operation, kind, words, files } = given;
		this.#readOne(id);
		const marks = this.marks(id);
		const held = marks.find((mark) => mark.operation === operation);
		const mark: Mark = words === "" && held != null
			? { ...held, files: Math.max(held.files, files) }
			: { operation, kind, length: words.length, digest: digest(words), files };
		this.put(id, [...marks.filter((other) => other !== held), mark]);
	}
	/** Keep `marks` as the draft `id`'s. Best-effort: storage the browser
	 * refuses keeps them in this tab alone. */
	put(id: string, marks: readonly Mark[]): void {
		if (marks.length === 0) return this.remove(id);
		this.#marks.set(id, marks);
		// best-effort: a refused write loses only another tab's or a reload's view of the marks.
		this.#storage.write(this.#prefix + id, JSON.stringify(marks));
		this.#changed();
	}
	/** The marks of the draft `id`, oldest first, which stay the same array
	 * until they change. */
	marks(id: string): readonly Mark[] {
		return this.#marks.get(id) ?? NONE;
	}
	/** Each mark of the draft `id` whose words `text` holds, but for the
	 * change `written`'s, whose words stand in the box as a message the person
	 * wrote. */
	placed(id: string, text: string, written?: string): Placed[] {
		const at = places(this.marks(id), text);
		const given = this.marks(id).filter((mark) => at.has(mark) && mark.operation !== written);
		const words = given.flatMap((mark) => {
			const start = at.get(mark);
			return mark.length > 0 && start != null ? [start] : [];
		});
		const first = words.length === 0 ? text.length : Math.min(...words);
		return given.map((mark) => ({ mark, followed: first > 0 }));
	}
	/** Whether `text`, in the draft `id`, is exactly words sends gave back as
	 * they sent them: one change's, or several joined by the blank lines that
	 * put each after the last. */
	exact(id: string, text: string): boolean {
		const at = places(this.marks(id), text);
		const spans = [...at].filter(([mark]) => mark.length > 0).sort(([, a], [, b]) => a - b);
		let next = 0;
		for (const [mark, start] of spans) {
			if (start !== next || !asSent(mark.kind)) return false;
			next = start + mark.length + 2;
		}
		return spans.length !== 0 && next === text.length + 2;
	}
	/** `text`, in the draft `id`, without the words the change `operation`
	 * gave back and the blank line joining them, or null when it does not hold
	 * them. */
	without(id: string, text: string, operation: string): string | null {
		const marks = this.marks(id);
		const mark = marks.find((held) => held.operation === operation);
		if (mark == null) return null;
		const start = places(marks, text).get(mark);
		return start == null ? null : cut(text, start, mark.length);
	}
	/** The draft `id` moved on to `text`: each mark whose words it no longer
	 * holds goes. */
	moved(id: string, text: string): void {
		const marks = this.marks(id);
		if (marks.length === 0) return;
		const at = places(marks, text);
		if (at.size !== marks.length) this.put(id, marks.filter((mark) => at.has(mark)));
	}
	/** The draft `id` stops asking for the files the change `operation` gave
	 * back: the person removed them or closed the note asking for them, or
	 * they reached another box. Its mark counts none, and goes when it marks
	 * no words either. */
	filesLeft(id: string, operation: string): void {
		const marks = this.marks(id);
		const held = marks.find((mark) => mark.operation === operation);
		if (held == null || held.files === 0) return;
		if (held.length === 0) return this.remove(id, operation);
		this.put(id, marks.map((mark) => mark === held ? { ...mark, files: 0 } : mark));
	}
	/** The files of the change `operation` reached the draft `id`, so no other
	 * draft asks for them again. */
	filesReached(id: string, operation: string): void {
		for (const other of [...this.#marks.keys()]) if (other !== id) this.filesLeft(other, operation);
	}
	/** Let go of the change `operation`'s mark in the draft `id`, or of all of
	 * them when none is named. */
	remove(id: string, operation?: string): void {
		const marks = this.#marks.get(id);
		if (marks == null) return;
		if (operation != null) {
			const left = marks.filter((mark) => mark.operation !== operation);
			if (left.length !== marks.length && left.length !== 0) return this.put(id, left);
			if (left.length !== 0) return;
		}
		this.#marks.delete(id);
		// best-effort: a removal the browser refuses leaves marks their words no longer match.
		this.#storage.remove(this.#prefix + id);
		this.#changed();
	}
	/** Each marked draft, with each change whose words it holds. */
	*entries(): Generator<[id: string, operation: string]> {
		for (const [id, marks] of this.#marks) for (const mark of marks) yield [id, mark.operation];
	}
	/** Every marked draft. */
	ids(): string[] {
		return [...this.#marks.keys()];
	}
	stop(): void {
		this.#stop();
		this.#listeners.clear();
	}
}
