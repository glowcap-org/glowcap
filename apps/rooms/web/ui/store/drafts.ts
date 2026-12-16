// What is ready to send in each conversation: its words, its files, the
// previews its links offer, and the posted line it changes instead, when it does.

import { type AttachmentView, conversationCarries } from "../conversation.ts";
import { type DraftPreview, reconcileDraftPreviews } from "../link_preview.ts";
import { type Draft, NO_DRAFT, type PageProjection } from "./projection.ts";
import { draftConv, type DraftKey, getConv } from "./convs.ts";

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

/** Whether `draft`, which changes a line, holds words or files the change did
 * not begin from. The page alone holds them: the session keeps no draft of an
 * edit. */
export function editChanged(draft: Draft): boolean {
	const from = draft.changedFrom;
	return from == null || draft.text !== from.text || draft.files.length !== 0 ||
		(draft.keeping?.length ?? 0) !== from.kept;
}

/** Give `files` back into the box at `key` with the change `operation`'s
 * words, after the files it holds: those of its message, or of the message it
 * saved while it changes a line. */
export function returnFiles(projection: PageProjection, key: string, operation: string, files: readonly File[]): void {
	if (files.length === 0) return;
	const draft = draftFor(projection, key);
	const returned = [...(draft.returned ?? []).filter((held) => held.operation !== operation), { operation, files }];
	setDraftOn(
		projection,
		key,
		draft.changing == null
			? { ...draft, files: [...draft.files, ...files], returned }
			: { ...draft, savedFiles: [...(draft.savedFiles ?? []), ...files], returned },
	);
}

/** Take the files the change `operation` gave back out of the box at `key`
 * again, as the room's copy of it arrived. Files other changes gave back stay. */
export function takeBackFiles(projection: PageProjection, key: string, operation: string): void {
	const draft = draftFor(projection, key);
	const taken = draft.returned?.find((held) => held.operation === operation);
	if (taken == null) return;
	const kept = (file: File) => !taken.files.includes(file);
	const returned = draft.returned?.filter((held) => held !== taken);
	setDraftOn(projection, key, {
		...draft,
		files: draft.changing == null ? draft.files.filter(kept) : draft.files,
		savedFiles: draft.savedFiles?.filter(kept),
		returned: returned?.length === 0 ? undefined : returned,
	});
}

/** Mark a preview as fetching. Only the page's browser controller starts a
 * preview that is already fetching, when it holds no request for that attempt,
 * as when a refused send restores a preview whose request the send ended. */
export function startDraftPreview(projection: PageProjection, key: DraftKey, id: number): DraftPreview | null {
	const draft = draftFor(projection, key);
	const preview = draft.previews.find((candidate) => candidate.id === id);
	if (preview?.state !== "offered" && preview?.state !== "fetching") return null;
	const fetching: DraftPreview = { ...preview, state: "fetching" };
	setDraftOn(projection, key, {
		...draft,
		previews: draft.previews.map((candidate) => candidate.id === id ? fetching : candidate),
	});
	return fetching;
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
	const draft = draftFor(projection, key);
	const preview = draft.previews.find((candidate) => candidate.id === id);
	if (preview?.state !== "fetching" || preview.attempt !== attempt) return;
	setDraftOn(projection, key, {
		...draft,
		previews: draft.previews.map((candidate) =>
			candidate.id === id ? { ...preview, ...outcome } as DraftPreview : candidate
		),
	});
}

export function removeDraftPreview(projection: PageProjection, key: DraftKey, id: number): void {
	const draft = draftFor(projection, key);
	const preview = draft.previews.find((candidate) => candidate.id === id);
	if (preview == null || preview.state === "removed") return;
	setDraftOn(projection, key, {
		...draft,
		previews: draft.previews.map((candidate) =>
			candidate.id === id ? { id, url: preview.url, state: "removed", attempt: preview.attempt } : candidate
		),
	});
}

export function retryDraftPreview(projection: PageProjection, key: DraftKey, id: number): void {
	const draft = draftFor(projection, key);
	const preview = draft.previews.find((candidate) => candidate.id === id);
	if (preview?.state !== "failed") return;
	setDraftOn(projection, key, {
		...draft,
		previews: draft.previews.map((candidate) =>
			candidate.id === id ? { id, url: preview.url, state: "offered", attempt: preview.attempt + 1 } : candidate
		),
	});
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
	const draft = draftFor(projection, key);
	setDraftOn(projection, key, {
		...draft,
		text,
		previews: [],
		changing: id,
		keeping: undefined,
		changedFrom: { text, kept: 0 },
		files: [],
		savedFiles: savedFiles(draft),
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
	const draft = draftFor(projection, key);
	setDraftOn(projection, key, {
		...draft,
		text: caption,
		previews: [],
		changing: id,
		keeping,
		changedFrom: { text: caption, kept: keeping.length },
		files: [],
		savedFiles: savedFiles(draft),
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

/** The files of the message `draft` keeps aside while it changes a line: its
 * own, or those it already set aside when it changes one already. */
function savedFiles(draft: Draft): readonly File[] | undefined {
	const files = draft.changing == null ? draft.files : draft.savedFiles;
	return files == null || files.length === 0 ? undefined : files;
}

/** Stop changing, leaving the line as it was posted and the composer holding
 * the files of the message it saved. */
export function cancelChange(
	projection: PageProjection,
	key: string | null = projection.get().activeKey,
): void {
	if (key == null) return;
	const draft = draftFor(projection, key);
	setDraftOn(projection, key, {
		...draft,
		text: "",
		previews: [],
		changing: undefined,
		keeping: undefined,
		changedFrom: undefined,
		files: draft.changing == null ? [] : draft.savedFiles ?? [],
		savedFiles: undefined,
	});
}

/** Add files to the draft at `key`. */
export function addDraftFiles(projection: PageProjection, files: readonly File[], key = projection.get().activeKey) {
	const draft = draftFor(projection, key);
	if (key != null) setDraftOn(projection, key, { ...draft, files: [...draft.files, ...files] });
}
/** Remove the file at `index` from the draft at `key`. Returns each change
 * whose given-back files have all left the box with it. */
export function removeDraftFile(
	projection: PageProjection,
	index: number,
	key = projection.get().activeKey,
): string[] {
	const draft = draftFor(projection, key);
	const removed = draft.files[index];
	if (key == null || removed == null) return [];
	const emptied: string[] = [];
	const returned = draft.returned?.flatMap((held) => {
		if (!held.files.includes(removed)) return [held];
		const files = held.files.filter((file) => file !== removed);
		if (files.length === 0) emptied.push(held.operation);
		return files.length === 0 ? [] : [{ ...held, files }];
	});
	setDraftOn(projection, key, {
		...draft,
		files: draft.files.filter((_, at) => at !== index),
		returned: returned?.length === 0 ? undefined : returned,
	});
	return emptied;
}
