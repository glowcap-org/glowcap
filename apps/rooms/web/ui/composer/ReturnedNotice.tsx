// What the composer's notice line says about words Rooms gave back into its
// box: one line naming every change that gave them back. The marks of those
// words say it, so every tab that holds them says it, while its box shows the
// message they came back to, and until each mark goes. Files given back are
// this tab's, so another tab, or this one after a reload, says they did not
// come back, until the person closes that note, sends from the box, or the
// files reach a box. Files this tab holds whose words another window sent
// stay named until they are sent or removed. An edit's box says in one line
// that words went to the message it set aside, and the whole line shows once
// the edit ends.
import { useSyncExternalStore } from "react";
import { useManagedSession } from "../session/managed/context.tsx";
import type { Mark, RestoreMarks } from "../session/managed/restore_marks.ts";
import type { Draft } from "../store/projection.ts";
import { Said } from "../Said.tsx";
import { IconButton } from "../IconButton.tsx";
import {
	composerWordsAside,
	composerWordsPlaced,
	filesFromElsewhere,
	type PlacedChange,
	returnedFilesClose,
} from "../../../lib/text/controls.ts";

/** What a message box shows of its draft. */
export type Shown = Pick<Draft, "text" | "changing" | "returned">;

/** What the notice line says, and the changes whose files it says did not
 * come back (`lost`), which closing it answers. */
export interface ReturnedRead {
	readonly said: string;
	readonly lost: readonly string[];
}

/** What the notice line says of `marks`, the words given back into the draft
 * `id`, which `draft` shows, or null when it says nothing. While the box holds
 * an edit, the session keeps the message it set aside as `saved`. The box's
 * own words and files the send `reported` gave back go unsaid, and stand as
 * the message the person was writing. An edit moved the box on, so the words
 * it set aside are said whatever gave them back. */
export function readReturned(
	restore: Pick<RestoreMarks, "placed">,
	id: string,
	marks: readonly Mark[],
	draft: Shown,
	saved = draft.text,
	reported?: string,
): ReturnedRead | null {
	if (draft.changing != null) {
		const aside = marks.length !== 0 && restore.placed(id, saved).some(({ mark }) => mark.length > 0);
		return aside ? { said: composerWordsAside, lost: [] } : null;
	}
	const placed = marks.length === 0 ? [] : restore.placed(id, draft.text, reported);
	const lost: string[] = [];
	const changes = placed.flatMap(({ mark }): PlacedChange[] => {
		const held = draft.returned?.find((files) => files.operation === mark.operation);
		const files = (held?.files.length ?? 0) > 0;
		if (held == null && mark.files > 0) lost.push(mark.operation);
		const words = mark.length > 0;
		const left = held == null ? mark.files : 0;
		return words || files || left > 0 ? [{ kind: mark.kind, words, files, lost: left }] : [];
	});
	const elsewhere = draft.returned?.some(({ operation, files }) =>
		files.length > 0 && !marks.some((mark) => mark.operation === operation)
	);
	const said = [
		changes.length === 0 ? "" : composerWordsPlaced(changes, placed.some(({ followed }) => followed)),
		elsewhere === true ? filesFromElsewhere : "",
	].filter((part) => part !== "").join(" ");
	return said === "" ? null : { said, lost };
}

/** Close the note `read` says on the draft `id`: it stops asking for the
 * files it says did not come back. */
export function closeFilesNote(restore: Pick<RestoreMarks, "filesLeft">, id: string, read: ReturnedRead): void {
	for (const operation of read.lost) restore.filesLeft(id, operation);
}

/** The notice for the words given back into the draft the session keeps as
 * `id`, which `draft` shows, but for those the send `reported` gave back with
 * the refusal the box says of it. */
export function ReturnedNotice({ id, draft, reported }: { id: string | null; draft: Shown; reported?: string }) {
	const { drafts } = useManagedSession();
	const { marks } = drafts;
	const read = () => id == null ? undefined : marks.marks(id);
	const held = useSyncExternalStore(marks.subscribe, read, read);
	const saved = id == null || draft.changing == null ? draft.text : drafts.text(id);
	const shown = id == null || held == null ? null : readReturned(marks, id, held, draft, saved, reported);
	if (id == null || shown == null) return null;
	return (
		<div className="action-feedback returned-notice">
			<Said kind="warning">{shown.said}</Said>
			{shown.lost.length > 0 && (
				<IconButton
					icon="close"
					label={returnedFilesClose}
					title={returnedFilesClose}
					size="small"
					variant="ghost"
					onClick={() => closeFilesNote(marks, id, shown)}
				/>
			)}
		</div>
	);
}
