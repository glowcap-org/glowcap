// Composer drafts belong to a conversation or thread, even while the page
// displays another one. A send may clear only the draft it observed.
import { type AttachmentView, conversationCarries } from "../conversation.ts";
import { type DraftPreview, reconcileDraftPreviews } from "../link_preview.ts";
import { draftConv, type DraftKey, getConv } from "./convs.ts";
import { type Draft, NO_DRAFT, type PageProjection } from "./projection.ts";

/** What is ready to send in a conversation, or an empty draft.
 *
 * Every reader of a draft goes through here, so "no row yet" and "a row that has
 * been emptied" are one answer rather than two the callers each have to handle. */
export function draftFor(projection: PageProjection, key: string | null): Draft {
	return (key === null ? undefined : projection.get().drafts.get(key)) ?? NO_DRAFT;
}

/** The draft of the conversation on screen. The composer only exists inside one,
 * so this is what it reads and what its verbs below write. */
export function activeDraft(projection: PageProjection): Draft {
	return draftFor(projection, projection.get().activeKey);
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
	// Previews are discovered only where the room keeps them. A room that
	// does not would drop the selection on send, and a chip a reader watched
	// load and then lost is worse than no chip at all.
	setDraftOn(projection, key, {
		...draft,
		text,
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
		| { readonly state: "ready"; readonly metadata: import("../link_preview.ts").OpenGraphMetadata }
		| { readonly state: "failed"; readonly failure: import("../link_preview.ts").PreviewFailure },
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
 * the composer remembers which line they belong to. */
export function startChange(
	projection: PageProjection,
	id: number,
	text: string,
	key = projection.get().activeKey,
): void {
	if (key == null) return;
	setDraftOn(projection, key, {
		...draftFor(projection, key),
		text,
		previews: [],
		changing: id,
		keeping: undefined,
		files: [],
	});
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
	if (key == null) return;
	setDraftOn(projection, key, {
		...draftFor(projection, key),
		text: caption,
		previews: [],
		changing: id,
		keeping,
		files: [],
	});
}

/** Drop one of the kept files from a file-line change, by its position among
 * them. A no-op when the composer is not changing a file line. */
export function dropKeptFile(projection: PageProjection, index: number, key = projection.get().activeKey): void {
	if (key == null) return;
	const draft = draftFor(projection, key);
	if (draft.keeping === undefined) return;
	setDraftOn(projection, key, { ...draft, keeping: draft.keeping.filter((_, at) => at !== index) });
}

/** Stop changing, leaving the line as it was posted and the composer empty. */
export function cancelChange(
	projection: PageProjection,
	key: string | null = projection.get().activeKey,
): void {
	if (key == null) return;
	setDraftOn(projection, key, {
		...draftFor(projection, key),
		text: "",
		previews: [],
		changing: undefined,
		keeping: undefined,
		files: [],
	});
}

/** Add files to the draft at `key`, or remove the one at `index`. */
export function addDraftFiles(projection: PageProjection, files: readonly File[], key = projection.get().activeKey) {
	const draft = draftFor(projection, key);
	if (key != null) setDraftOn(projection, key, { ...draft, files: [...draft.files, ...files] });
}
export function removeDraftFile(projection: PageProjection, index: number, key = projection.get().activeKey) {
	const draft = draftFor(projection, key);
	if (key != null) setDraftOn(projection, key, { ...draft, files: draft.files.filter((_, at) => at !== index) });
}
