// What the composer's notice line says about words Rooms gave back into its
// box: one line naming every change that gave them back. The marks of those
// words say it, so every tab that holds them says it, while its box shows the
// message they came back to, and until each mark goes. Files given back are
// this tab's, so another tab, or this one after a reload, says they did not
// come back.
import { useSyncExternalStore } from "react";
import { useManagedSession } from "../session/managed/context.tsx";
import type { Mark, RestoreMarks } from "../session/managed/restore_marks.ts";
import type { Draft } from "../store/projection.ts";
import { Said } from "../Said.tsx";
import { composerWordsPlaced, type PlacedChange } from "../../../lib/text/controls.ts";

/** What the notice line says of `marks`, the words given back into the draft
 * `id`, which `draft` shows, or null when it says nothing. An open edit says
 * nothing. */
export function returnedNotice(
	restore: Pick<RestoreMarks, "placed">,
	id: string,
	marks: readonly Mark[],
	draft: Pick<Draft, "text" | "changing" | "returned">,
): string | null {
	if (marks.length === 0 || draft.changing != null) return null;
	const placed = restore.placed(id, draft.text);
	const changes = placed.flatMap(({ mark }): PlacedChange[] => {
		const held = draft.returned?.find((files) => files.operation === mark.operation);
		const files = (held?.files.length ?? 0) > 0;
		const lost = held == null ? mark.files : 0;
		const words = mark.length > 0;
		return words || files || lost > 0 ? [{ kind: mark.kind, words, files, lost }] : [];
	});
	if (changes.length === 0) return null;
	return composerWordsPlaced(changes, placed.some(({ followed }) => followed));
}

/** The notice for the words given back into the draft the session keeps as
 * `id`, which `draft` shows. */
export function ReturnedNotice({ id, draft }: {
	id: string | null;
	draft: Pick<Draft, "text" | "changing" | "returned">;
}) {
	const { marks } = useManagedSession().drafts;
	const read = () => id == null ? undefined : marks.marks(id);
	const held = useSyncExternalStore(marks.subscribe, read, read);
	const said = id == null || held == null ? null : returnedNotice(marks, id, held, draft);
	if (said == null) return null;
	return (
		<div className="action-feedback">
			<Said kind="warning">{said}</Said>
		</div>
	);
}
