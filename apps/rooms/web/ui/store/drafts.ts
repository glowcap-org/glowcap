// Composer drafts belong to a conversation or thread, even while the page
// displays another one. A send may clear only the draft it observed.
import { type AttachmentView, type Conv, conversationCarries, isSessionConv } from "../rooms/conversation.ts";
import { type DraftPreview, reconcileDraftPreviews } from "../content/link_preview.ts";
import { draftConv, type DraftKey, getConv } from "./convs.ts";
import { type Draft, NO_DRAFT, type PageProjection } from "./projection.ts";

/** What is ready to send in a conversation, or an empty draft.
 *
 * Every reader of a draft goes through here, so "no row yet" and "a row that has
 * been emptied" are one answer rather than two the callers each have to handle. */
export function draftFor(projection: PageProjection, key: string | null = projection.get().activeKey): Draft {
	return (key === null ? undefined : projection.get().drafts.get(key)) ?? NO_DRAFT;
}

/** Each edit has its own immutable identity, including an explicit clear.
 * Pending submissions use that identity to distinguish a newer empty draft
 * from the empty draft they left behind. Untouched conversations have no row.
 * Touched rows are bounded by open conversations and retire with them. */
function setDraftOn(projection: PageProjection, key: string, next: Draft): void {
	if (!projection.get().convs.has(draftConv(key))) return;
	const drafts = new Map(projection.get().drafts);
	drafts.set(key, next);
	projection.set({ drafts });
}

/** Drafts the page wrote for the reader, as it wrote them. An edit makes a new
 * draft, so one still here holds no words of theirs. */
const untouched = new WeakSet<Draft>();
/** Drafts whose change landed while another draft stood over them. */
const finished = new WeakSet<Draft>();
/** The draft each one was before the page put it over something else. */
const moved = new WeakMap<Draft, Draft>();
const original = (draft: Draft): Draft => moved.get(draft) ?? draft;

/** What `draft` interrupted and gives way to. */
function asideOf(draft: Draft): Draft | undefined {
	let aside = draft.aside;
	while (aside != null && finished.has(original(aside))) aside = aside.aside;
	return aside;
}

/** `draft` with nothing of the reader's changed, standing over `aside`. */
function over(draft: Draft, aside: Draft | undefined): Draft {
	const next = { ...draft, aside };
	moved.set(next, original(draft));
	if (untouched.has(draft)) untouched.add(next);
	return next;
}

/** The change to line `id` among `draft` and what it interrupted. */
function changeTo(draft: Draft | undefined, id: number): Draft | undefined {
	return draft == null || draft.changing === id ? draft : changeTo(asideOf(draft), id);
}

/** `draft` and what it interrupted, without `lifted`. */
function without(draft: Draft | undefined, lifted: Draft): Draft | undefined {
	if (draft == null) return undefined;
	return draft === lifted ? asideOf(draft) : over(draft, without(asideOf(draft), lifted));
}

/** The draft that takes the composer once `draft` leaves it: what it
 * interrupted, or a new empty one. A preview whose request ended when it was
 * set aside is offered again. */
export function draftAfter(draft: Draft): Draft {
	const aside = asideOf(draft);
	if (aside == null) return { text: "", files: [], previews: [] };
	if (!aside.previews.some((preview) => preview.state === "fetching")) return aside;
	return {
		...aside,
		previews: aside.previews.map((preview) =>
			preview.state === "fetching"
				? { id: preview.id, url: preview.url, state: "offered", attempt: preview.attempt + 1 }
				: preview
		),
	};
}

/** Whether `draft` stands over the reader's own, as a change to a line or a
 * command written over their words. The session keeps their own draft all the
 * while and hears nothing of this one. */
export function standsOver(draft: Draft): boolean {
	return draft.changing != null || asideOf(draft) != null;
}

/** Whether `draft` has anything to show in its field, which stands while it
 * does wherever the reader can write. */
export function fillsField(draft: Draft): boolean {
	return standsOver(draft) || draft.text !== "" || draft.files.length > 0;
}

/** Whether `draft` stands over the reader's own and holds nothing they wrote. */
export function untouchedOver(draft: Draft): boolean {
	return standsOver(draft) && untouched.has(draft);
}

/** Whether the session keeps drafts of `conv` at `thread`: a conversation's own,
 * and each of a room's threads'. */
export function sessionKeeps(conv: Conv | null | undefined, thread: string | null | undefined): boolean {
	return conv != null && isSessionConv(conv) && (thread == null || conv.type === "room");
}

/** Whether this page alone holds something of `draft`: its files, words the
 * reader wrote over their own draft, or words that became their own and the
 * session has yet to hear. */
export function heldHereAlone(draft: Draft): boolean {
	const aside = asideOf(draft);
	return draft.files.length > 0 || draft.unkept === true || (standsOver(draft) && !untouched.has(draft)) ||
		(aside != null && heldHereAlone(aside));
}

/** Whether the reader wrote or picked something `draft` holds, wherever else it
 * is kept. */
export function holdsWork(draft: Draft): boolean {
	const aside = asideOf(draft);
	return draft.files.length > 0 || (draft.text.trim() !== "" && !untouched.has(draft)) ||
		(aside != null && holdsWork(aside));
}

/** Asked now, and answered whenever it is called: whether the reader has
 * since written to the conversation then on screen. */
export function writtenSince(projection: PageProjection): () => boolean {
	const { drafts } = projection.get();
	return () => {
		const { activeKey, drafts: now } = projection.get();
		return activeKey !== null &&
			[...now].some(([key, draft]) =>
				draftConv(key) === activeKey && draft.text.trim() !== "" && !untouched.has(draft) &&
				draft.text !== (drafts.get(key)?.text ?? "")
			);
	};
}

/** Say whether a gesture sent from the composer at `key` waits behind another.
 * It has left the composer, and no session holds it yet. */
export function setSendWaiting(projection: PageProjection, key: string, waiting: boolean): void {
	const next = new Set(projection.get().waitingSends);
	if (waiting) next.add(key);
	else next.delete(key);
	projection.set({ waitingSends: next });
}

/** Put a draft the page wrote in the composer, setting aside what the reader
 * had there. */
function interrupt(projection: PageProjection, key: string, next: Draft): void {
	const current = draftFor(projection, key);
	const theirs = !untouched.has(current) &&
		(current.changing != null || current.files.length > 0 || current.text.trim() !== "");
	const aside = theirs ? current : asideOf(current);
	// A line has one unfinished change, so a change set aside comes forward with
	// the reader's words rather than leaving them to return after this one.
	const begun = next.changing == null ? undefined : changeTo(aside, next.changing);
	if (begun != null) {
		setDraftOn(projection, key, over(begun, without(aside, begun)));
		return;
	}
	const draft = { ...next, aside };
	untouched.add(draft);
	setDraftOn(projection, key, draft);
}

/** Write a command for the reader to finish and send. */
export function startCommand(projection: PageProjection, text: string, key: string): void {
	interrupt(projection, key, { text, files: [], previews: [] });
}

/** Put down what the composer holds and take up what it interrupted. A line
 * being changed stays as it was posted. */
export function resumeDraft(projection: PageProjection, key: string | null = projection.get().activeKey): void {
	if (key != null) setDraftOn(projection, key, draftAfter(draftFor(projection, key)));
}

/** The change `draft` made has landed, so it is never taken up again. Says
 * whether it still held the composer, which then takes up what it interrupted. */
export function finishChange(projection: PageProjection, key: string, draft: Draft): boolean {
	finished.add(original(draft));
	const later = draftFor(projection, key);
	if (original(later) === original(draft)) return replaceDraft(projection, key, later, draftAfter(later));
	if (later.aside != null && !standsOver(later)) {
		setDraftOn(projection, key, { ...later, aside: undefined, unkept: true });
	}
	return false;
}

/** `draft` once the lines `retired` names can no longer be changed. Words and
 * files of the reader's stay, to be sent as a new line. A change they had not
 * touched holds only the line's own words, and goes with it. Null when nothing
 * is left of it. */
export function detachedDraft(draft: Draft, retired: (id: number) => boolean): Draft | null {
	const held = asideOf(draft);
	const aside = held == null ? undefined : detachedDraft(held, retired) ?? undefined;
	const lost = draft.changing != null && retired(draft.changing);
	if (!lost && aside === held) return draft;
	if (lost && ((draft.text === "" && draft.files.length === 0) || untouched.has(draft))) {
		return aside ?? null;
	}
	const left = { ...draft, aside, ...(lost ? { changing: undefined, keeping: undefined } : {}) };
	return standsOver(left) ? left : { ...left, unkept: true };
}

/** The words of the draft at `key` became the reader's own. Unless
 * `under` is empty, the session keeps those other words of theirs, which these
 * now stand over. */
export function draftKept(projection: PageProjection, key: string, under: string): void {
	const draft = draftFor(projection, key);
	const aside = under === "" ? draft.aside : { text: under, files: [], previews: [] };
	setDraftOn(projection, key, { ...draft, aside, unkept: undefined });
}

/** Replace only the draft an asynchronous submission observed. A later edit,
 * file selection, or retired conversation keeps ownership of its own state. */
export function replaceDraft(
	projection: PageProjection,
	key: string,
	expected: Draft,
	next: Draft,
): boolean {
	if (!projection.get().convs.has(draftConv(key)) || draftFor(projection, key) !== expected) return false;
	setDraftOn(projection, key, next);
	return true;
}

/** Write a conversation's draft text. The composer types into whoever is on
 * screen. A send names the conversation that was composed, because a command
 * may have already put that conversation away. */
export function setDraft(
	projection: PageProjection,
	text: string,
	key: string | null = projection.get().activeKey,
): void {
	if (key == null) return;
	const draft = draftFor(projection, key);
	// The same words are the same change to a line, so a second Enter joins the
	// one being sent rather than asking for another.
	if (draft.changing != null && draft.text === text) return;
	// Previews are discovered only where the room keeps them. A room that
	// does not would drop the selection on send, and a chip a reader watched
	// load and then lost is worse than no chip at all.
	setDraftOn(projection, key, {
		...draft,
		text,
		unkept: undefined,
		previews: draft.changing == null && projection.get().server != null &&
				conversationCarries(getConv(projection, draftConv(key)), "previews")
			? reconcileDraftPreviews(draft.previews, text, () => projection.allocItemId())
			: [],
	});
}

/** Replace one preview. Unrelated edits keep the identities of every other
 * request, and a stale transition leaves the draft itself untouched. */
function updatePreview(
	projection: PageProjection,
	key: DraftKey,
	id: number,
	change: (preview: DraftPreview) => DraftPreview | null,
): DraftPreview | null {
	const draft = draftFor(projection, key);
	const index = draft.previews.findIndex((preview) => preview.id === id);
	const current = draft.previews[index];
	if (current == null) return null;
	const next = change(current);
	if (next != null && next !== current) {
		setDraftOn(projection, key, { ...draft, previews: draft.previews.with(index, next) });
	}
	return next;
}

export function startDraftPreview(projection: PageProjection, key: DraftKey, id: number): DraftPreview | null {
	return updatePreview(projection, key, id, (preview) => {
		if (preview.state === "fetching") return preview;
		return preview.state === "offered" ? { ...preview, state: "fetching" } : null;
	});
}

export function settleDraftPreview(
	projection: PageProjection,
	key: DraftKey,
	id: number,
	attempt: number,
	outcome:
		| { readonly state: "ready"; readonly metadata: import("../content/link_preview.ts").OpenGraphMetadata }
		| { readonly state: "failed"; readonly failure: import("../content/link_preview.ts").PreviewFailure },
): void {
	updatePreview(
		projection,
		key,
		id,
		(preview) => preview.state === "fetching" && preview.attempt === attempt ? { ...preview, ...outcome } : null,
	);
}

export function removeDraftPreview(projection: PageProjection, key: DraftKey, id: number): void {
	updatePreview(
		projection,
		key,
		id,
		(preview) =>
			preview.state === "removed" ? null : { id, url: preview.url, state: "removed", attempt: preview.attempt },
	);
}

export function retryDraftPreview(projection: PageProjection, key: DraftKey, id: number): void {
	updatePreview(
		projection,
		key,
		id,
		(preview) =>
			preview.state === "failed"
				? { id, url: preview.url, state: "offered", attempt: preview.attempt + 1 }
				: null,
	);
}

/** Begin changing a line already posted: its words go into the composer, and
 * the composer remembers which line they belong to. Pressed again on a line
 * with a change begun, it leaves the words as they stand. */
export function startChange(
	projection: PageProjection,
	id: number,
	text: string,
	key = projection.get().activeKey,
): void {
	if (key == null || draftFor(projection, key).changing === id) return;
	interrupt(projection, key, { text, previews: [], changing: id, files: [] });
}

/** Begin changing a file line's files: its caption goes into the composer and
 * its current files fill it as removable chips, with room to add more. */
export function startRefile(
	projection: PageProjection,
	id: number,
	caption: string,
	keeping: readonly AttachmentView[],
	key = projection.get().activeKey,
): void {
	if (key == null || draftFor(projection, key).changing === id) return;
	interrupt(projection, key, { text: caption, previews: [], changing: id, keeping, files: [] });
}

/** Drop one of the kept files from a file-line change, by its position among
 * them. A no-op when the composer is not changing a file line. */
export function dropKeptFile(projection: PageProjection, index: number, key = projection.get().activeKey): void {
	if (key == null) return;
	const draft = draftFor(projection, key);
	if (draft.keeping === undefined) return;
	setDraftOn(projection, key, { ...draft, keeping: draft.keeping.filter((_, at) => at !== index) });
}

/** Add files to the draft at `key`, or remove the one at `index`. */
export function addDraftFiles(projection: PageProjection, files: readonly File[], key = projection.get().activeKey) {
	const draft = draftFor(projection, key);
	if (key != null) setDraftOn(projection, key, { ...draft, files: [...draft.files, ...files] });
}
export function removeDraftFile(projection: PageProjection, index: number, key: string | null) {
	const draft = draftFor(projection, key);
	if (key != null) setDraftOn(projection, key, { ...draft, files: draft.files.filter((_, at) => at !== index) });
}
