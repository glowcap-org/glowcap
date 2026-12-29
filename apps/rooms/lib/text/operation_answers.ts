// What the session answers to a change of capabilities or an operator's act.
//
// The page needs these before it opens an operations pane, so they stay apart
// from the panes' words in `ops.ts` and `operator.ts`.

export const holdingsSetChanged = "The saved links changed. Your unsaved edits are still here.";
export const holdingsSetSaved = "Links saved.";
export const operatorInventorySelectionChanged = "The operator selection changed. Refresh the inventory.";
/** For one room that went, when what was kept of it could not be erased. */
export function operatorRoomUnfinished(why: string): string {
	return `The room is gone, but cleaning up after it didn’t finish. ${why}`;
}
