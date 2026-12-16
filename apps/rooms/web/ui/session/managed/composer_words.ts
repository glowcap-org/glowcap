// Where a submitted draft's words go: out of the message box when they send,
// back when the send did not go through or may not have, and out again when
// the room's copy of the line arrives. A change to a line ends back at the
// message the person was writing before it.
import * as store from "../../store.ts";
import type { PageProjection } from "../../store/projection.ts";
import { type ChatItem, type Conv, isSessionConv, type SessionConv } from "../../conversation.ts";
import { refusalText } from "../../../../lib/text/failure.ts";
import type { ManagedRoomsSession } from "./session.ts";
import { TYPING_SOURCE } from "./typing.ts";
import { placeWords } from "./draft_projection.ts";
import type { Mark } from "./restore_marks.ts";
import { composerWaits, type SentFiles, type SentKind } from "./composer_waits.ts";

type Draft = ReturnType<typeof store.draftFor>;

/** The composer's words over `projection` and `session`. A send that ends
 * giving its words back while the page sends it now (`sending`) leaves them to
 * its own gesture. */
export function composerWords(
	projection: PageProjection,
	session: ManagedRoomsSession,
	sending: (id: string) => boolean,
) {
	const { awaitEnd, forgetEnd, holdFiles, clearOnArrival } = composerWaits(
		projection,
		session,
		sending,
		giveBackUnclaimed,
	);
	/** Cleared drafts whose lines typing waits for. */
	const linesOut = new WeakSet<Draft>();
	/** The marks of words given back that each cleared draft's send took out
	 * of the box, which a send refused before it went out puts back with them. */
	const marksOut = new WeakMap<Draft, readonly Mark[]>();
	/** Whether the draft of `row` at `thread` is kept by the session, which
	 * keeps the conversation's own and each of a room's threads'. */
	const kept = (row: Conv, thread: string | undefined): row is SessionConv =>
		isSessionConv(row) && (thread == null || row.type === "room");
	/** The key the session keeps the draft of `row` at `thread` under. */
	const slot = (row: SessionConv, thread: string | undefined) => store.draftKey(row.persistId, thread);
	/** End `draft`, a change to a line, in `row` at `thread`, unless another
	 * draft took its place, and show the message the session kept meanwhile.
	 * Says whether it ended. */
	function clearChanged(row: SessionConv, thread: string | undefined, draft: Draft): boolean {
		const key = store.draftKey(row.key, thread);
		if (store.draftFor(projection, key) !== draft) return false;
		store.cancelChange(projection, key);
		if (kept(row, thread)) store.setDraft(projection, session.drafts.text(slot(row, thread)), key);
		return true;
	}
	/** End a change draft whose change went through without its own completion
	 * running, as when its result expired, so pressing again does not repeat
	 * it. */
	function settleChanged(row: Conv, thread: string | undefined, draft: Draft): void {
		if (draft.changing != null && isSessionConv(row)) clearChanged(row, thread, draft);
	}
	/** End `draft`, a change to a line whose outcome stayed unknown, once the
	 * line `id` shows it (`shows`). */
	function clearChangeOnArrival(
		row: SessionConv,
		thread: string | undefined,
		id: number,
		draft: Draft,
		shows: (line: ChatItem) => boolean,
	): void {
		clearOnArrival(row, thread, id, draft, shows, () => {
			clearChanged(row, thread, draft);
		});
	}
	function clearSubmission(row: Conv, thread: string | undefined, draft: Draft): Draft | undefined {
		const cleared: Draft = { ...draft, text: "", files: [], previews: [], returned: undefined };
		if (!store.replaceDraft(projection, store.draftKey(row.key, thread), draft, cleared)) return;
		if (kept(row, thread)) {
			const id = slot(row, thread);
			const marks = session.drafts.marks.marks(id);
			if (marks.length !== 0) marksOut.set(cleared, marks);
			// The send carries the words and files given back, so their marks go
			// with them. A send with files answers every change whose files did
			// not come back here, and files another window holds stay marked there
			// until then.
			session.drafts.stage(id, "");
			const carried = new Set((draft.returned ?? []).map(({ operation }) => operation));
			for (const mark of marks) {
				const answered = draft.files.length > 0 && mark.length === 0;
				if (carried.has(mark.operation) || answered) session.drafts.marks.remove(id, mark.operation);
			}
			session.drafts.sync(id);
		}
		return cleared;
	}
	/** Put `draft`, a send that never went out, back in place of `cleared`.
	 * When the person moved on from `cleared`, a send's words and files
	 * (`send`) follow what the box holds now, as typed (`placeWords`), and
	 * anything else stays out. */
	function restoreSubmission(
		row: Conv,
		thread: string | undefined,
		cleared: Draft,
		draft: Draft,
		send = false,
	): void {
		settleLine(row, cleared, false);
		if (!store.replaceDraft(projection, store.draftKey(row.key, thread), cleared, draft)) {
			if (send && kept(row, thread)) {
				placeWords(projection, session, row, thread, draft, crypto.randomUUID(), "typed");
			}
			return;
		}
		if (!kept(row, thread)) return;
		session.drafts.stage(slot(row, thread), draft.text);
		session.drafts.sync(slot(row, thread));
		// Words given back go back with their marks, so they stay words.
		const marks = marksOut.get(cleared);
		if (marks != null) session.drafts.marks.put(slot(row, thread), marks);
	}
	/** Put `words`, the words and files of the send `id` exactly as it sent
	 * them, which did not go through or may not have (`kind`), back into the
	 * place of `cleared`, the box the send emptied, marked by `id` so they go
	 * again as they went and a reload still recognizes the room's copy. They
	 * leave again when the room's copy of the line `line` arrives. A box the
	 * person wrote in meanwhile takes them after its message (`placeWords`). */
	function giveBack(
		row: Conv,
		thread: string | undefined,
		cleared: Draft,
		words: Draft,
		id: string,
		line: number,
		kind: SentKind,
	): void {
		settleLine(row, cleared, false);
		const key = store.draftKey(row.key, thread);
		const { previews } = words;
		const unchanged = store.replaceDraft(
			projection,
			key,
			cleared,
			kept(row, thread) ? { ...cleared, previews } : words,
		);
		if (kept(row, thread)) placeWords(projection, session, row, thread, words, id, kind);
		if (!unchanged) return;
		const shown = store.draftFor(projection, key);
		clearOnArrival(row, thread, line, shown, store.copyShown, () => clearSubmission(row, thread, shown));
	}
	/** Put the words of the send `id` that did not go through, or may not have
	 * (`kind`), and that no gesture here waited on, as one sent before a reload
	 * or one whose box moved on, into the message box it was sent from, its
	 * conversation's or a thread's, exactly as they went (`placeWords`), with
	 * the files this tab holds for it (`files`), marked so they go again as they
	 * went and the room's copy takes them out again. Files alone come back to
	 * the window holding them when another window ended the send, which gave
	 * its words back there. */
	function giveBackUnclaimed(
		id: string,
		words: store.SentWords | undefined,
		files: SentFiles | undefined,
		kind: SentKind,
	): void {
		const conversation = words?.conversation ?? files?.conversation;
		if (conversation == null) return;
		const row = store.convByPersistId(projection, conversation);
		const thread = words == null ? files?.thread : words.place?.kind === "in" ? words.place.word : undefined;
		if (row == null || !kept(row, thread)) return;
		const returned = { text: words?.text ?? "", files: files?.files ?? [], sent: words?.files };
		placeWords(projection, session, row, thread, returned, id, kind);
	}
	/** Stop changing a line in `row`'s box at `thread`, which shows the message
	 * the session keeps again. */
	function cancelChange(row: Conv, thread: string | undefined): void {
		const key = store.draftKey(row.key, thread);
		const draft = store.draftFor(projection, key);
		if (draft.changing == null) return;
		if (isSessionConv(row)) clearChanged(row, thread, draft);
		else store.cancelChange(projection, key);
	}
	/** Typing in `row` waits for the line `cleared` leaves as. */
	function lineLeft(row: SessionConv, cleared: Draft): void {
		session.typing.lineLeft(row.persistId);
		linesOut.add(cleared);
	}
	/** Typing in `row` hears what became of the line `cleared` left as. When
	 * it waited for the line it hears the first answer. A line it did not
	 * wait for, an uploaded one or one whose answer came late, is told only
	 * when it lands, because it ended this member's typing where it arrived. */
	function settleLine(row: Conv, cleared: Draft | undefined, landed: boolean): void {
		if (cleared == null || !isSessionConv(row)) return;
		const waited = linesOut.delete(cleared);
		if (!waited && !landed) return;
		if (store.getConv(projection, row.key) == null) return session.typing.forget(row.persistId);
		const told = waited
			? session.typing.lineSettled(row.persistId, landed)
			: session.typing.lineLanded(row.persistId);
		void told.catch((error: unknown) => {
			store.noteTrouble(projection, TYPING_SOURCE, refusalText(error));
		});
	}
	return {
		awaitEnd,
		forgetEnd,
		holdFiles,
		kept,
		slot,
		clearChanged,
		settleChanged,
		clearChangeOnArrival,
		clearSubmission,
		restoreSubmission,
		giveBack,
		cancelChange,
		lineLeft,
		settleLine,
	};
}
