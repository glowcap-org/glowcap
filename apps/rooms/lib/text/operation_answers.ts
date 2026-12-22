// What the session answers to a change of capabilities or an operator's act.
//
// The page needs these before it opens an operations pane, so they stay apart
// from the panes' words in `ops.ts` and `operator.ts`.

export const holdingsSetChanged = "The saved links changed. Your unsaved edits are still here.";
export const holdingsSetSaved = "Links saved.";
export const operatorSweepSelectionChanged =
	"The operator selection changed. Review the inventory before starting another sweep.";
export const operatorInventorySelectionChanged = "The operator selection changed. Refresh the inventory.";
export const operatorSweepFilterRequired = "Choose a search or a reference kind before sweeping.";
export const operatorForgetReceiptInvalid = "The directory returned an invalid room erasure receipt.";
