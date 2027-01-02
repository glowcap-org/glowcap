// What the card of unfinished changes says: where the read stands, what became
// of the changes acted on, and the rows still open.
import { useEffect, useEffectEvent } from "react";
import { focusUnplaced } from "../../behavior/focus.ts";
import { LoadingRows } from "../../controls/Loading.tsx";
import { Said } from "../../controls/Said.tsx";
import type { useOpenChanges } from "../../session/changes/open_changes.ts";
import {
	recoveryLead,
	recoveryListAway,
	recoveryListUnread,
	recoveryReading,
} from "../../../../lib/text/recovery_list.ts";
import type { RecoveryActs } from "./recovery_acts.ts";
import { SessionRecoveryList } from "./SessionRecoveryList.tsx";

export function SessionRecoveryBody({ open, read, acts, onLeft }: {
	open: boolean;
	read: ReturnType<typeof useOpenChanges>;
	acts: RecoveryActs;
	/** What held the focus is gone. */
	onLeft(): void;
}) {
	const { rows, changes: items, failure: unread, away } = read;
	const reading = rows == null && unread === "";
	// The last row went and what became of it is still said, so the card stays.
	const spent = open && rows != null && items.length === 0;
	const left = useEffectEvent(onLeft);
	useEffect(() => {
		if (spent && focusUnplaced()) left();
	}, [spent]);
	return (
		<>
			{
				/* Held in place until the first read settles, so the count does not
				   change under the reader. A failed read settles it too: the card
				   then says what it could not read, where the count would be. */
			}
			{unread !== ""
				? away
					? <Said kind="warning">{recoveryListAway}</Said>
					: <Said kind="failure">{recoveryListUnread(unread)}</Said>
				: reading && items.length === 0
				? <LoadingRows said={recoveryReading} />
				: (
					<p className="lead" role="status">
						{reading ? recoveryReading : recoveryLead(items.length)}
					</p>
				)}
			{Object.entries(acts.ended).map(([id, end]) => (
				<Said key={id} kind={end.committed ? "success" : "warning"}>{end.words}</Said>
			))}
			{items.length > 0 && <SessionRecoveryList items={items} reading={reading} acts={acts} onLeft={onLeft} />}
		</>
	);
}
