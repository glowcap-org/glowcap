// The session's drafts reach the message boxes that show them: a conversation's
// own and each of a room's threads'. Words Rooms puts into a box that may hold
// a message go in by one rule, and words the page gave back for a change leave
// their box again once the room's copy of that change reached the page.
import * as store from "../../store.ts";
import type { PageProjection } from "../../store/projection.ts";
import { isSessionConv, type SessionConv } from "../../conversation.ts";
import type { ConversationIntent } from "./model.ts";
import type { ManagedRoomsSession } from "./session.ts";
import { keptDraft } from "./drafts.ts";
import type { ReturnedKind } from "./restore_marks.ts";

type Drafts = Pick<ManagedRoomsSession, "drafts">;

/** Show in `conversation`'s boxes the drafts the session keeps for `row`, its
 * own and its threads', in each box no change to a line is being written in.
 * A thread draft the session let go, because another tab sent it, empties. */
export function projectDrafts(
	projection: PageProjection,
	session: Drafts,
	conversation: SessionConv,
	row: ConversationIntent,
): void {
	const draft = store.draftFor(projection, conversation.key);
	const text = draft.changing == null ? session.drafts.value(row.id, row.draft) : draft.text;
	if (draft.text !== text) store.setDraft(projection, text, conversation.key);
	if (row.kind !== "room") return;
	const words = (row.threadDrafts ?? []).map((kept) => kept.word);
	for (const key of projection.get().drafts.keys()) {
		const word = store.draftThread(key);
		if (word != null && store.draftConv(key) === conversation.key) words.push(word);
	}
	for (const word of new Set(words)) {
		const kept = store.draftKey(row.id, word);
		const text = session.drafts.value(kept, keptDraft(row, kept));
		const shown = store.draftFor(projection, store.draftKey(conversation.key, word));
		if (shown.changing == null && shown.text !== text) {
			store.setDraft(projection, text, store.draftKey(conversation.key, word));
		}
	}
}

/** Words, with any files, Rooms gives back into a message box, and how many
 * files the change sent (`sent`), which this tab may no longer hold. */
export interface ReturnedWords {
	readonly text: string;
	readonly files: readonly File[];
	readonly sent?: number;
}

/** Put `words` into `row`'s message box at `thread`, whose message the
 * session keeps: they fill the message when it is empty, and otherwise follow
 * it after a blank line, and their files follow its files. The session keeps
 * the result, and the box shows it once no change to a line is written there.
 * The words are marked as the change `operation`'s, of `kind`, beside any
 * other change's, so the room's copy of it takes them out again. Its files
 * reaching this box stop every other box asking for them. An edit's
 * words (`edit`) take the place of that edit. The marks are what the
 * composer's notice line says, in every tab. */
export function placeWords(
	projection: PageProjection,
	session: Drafts,
	row: SessionConv,
	thread: string | undefined,
	words: ReturnedWords,
	operation: string,
	kind: ReturnedKind,
): void {
	const files = Math.max(words.files.length, words.sent ?? 0);
	if (words.text === "" && files === 0) return;
	const key = store.draftKey(row.key, thread);
	const id = store.draftKey(row.persistId, thread);
	// Files alone leave the message as it is, which another window may have
	// just given the same change's words back into.
	if (words.text !== "") {
		const box = store.draftFor(projection, key);
		const saved = box.changing == null && kind !== "edit" ? box.text : session.drafts.text(id);
		const text = saved === "" ? words.text : `${saved}\n\n${words.text}`;
		if (box.changing == null) store.setDraft(projection, text, key);
		session.drafts.stage(id, text);
		session.drafts.sync(id);
	}
	store.returnFiles(projection, key, operation, words.files);
	session.drafts.restored(id, { operation, kind, words: words.text, files });
	if (words.files.length > 0) session.drafts.marks.filesReached(id, operation);
	takeBackCopied(projection, session, row, thread, operation);
}

/** Take the words and files the page gave back for the change `operation` out
 * of `row`'s message box at `thread` again, as they are unchanged, once the
 * room's copy of it reached the page. A message the box held before them
 * stays. The box shows the result only when no change to a line is being
 * written there. */
export function takeBackCopied(
	projection: PageProjection,
	session: Drafts,
	row: SessionConv,
	thread: string | undefined,
	operation: string,
): void {
	if (!store.holdsCopy(projection, operation)) return;
	const id = store.draftKey(row.persistId, thread);
	const before = session.drafts.text(id);
	const left = session.drafts.copyArrived(id, operation);
	if (left == null) return;
	const key = store.draftKey(row.key, thread);
	const shown = store.draftFor(projection, key);
	if (shown.changing == null && shown.text === before) store.setDraft(projection, left, key);
	store.takeBackFiles(projection, key, operation);
}

/** Take back every word given back whose change's copy already reached the
 * page, from each draft the session now holds. A copy that arrived before the
 * session held its draft clears it here, once it does. */
export function takeBackAllCopied(projection: PageProjection, session: Drafts): void {
	for (const [id, operation] of session.drafts.marks.entries()) {
		if (!store.holdsCopy(projection, operation)) continue;
		const row = store.convByPersistId(projection, store.draftConv(id));
		if (row != null && isSessionConv(row)) {
			takeBackCopied(projection, session, row, store.draftThread(id), operation);
		}
	}
}
