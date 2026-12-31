// The words a view says in place of a drawing or beside one: why nothing
// newer is drawn, and a way to ask again when asking may help. The opened
// view tells a reader of its note as a status. A line's card keeps its note
// quiet, since one host going away would otherwise be told once per card.
import { Button } from "../controls/Button.tsx";
import { liveRetry } from "../../../lib/text/live.ts";
import type { Ref } from "react";

export function LiveNote(
	{ note, retry = false, onRetry, retryBusy = false, retryRef, spoken = false }: {
		note: string;
		retry?: boolean;
		onRetry?: () => void;
		retryBusy?: boolean;
		retryRef?: Ref<HTMLButtonElement>;
		/** Whether a reader is told of the note, as the opened view tells it. */
		spoken?: boolean;
	},
) {
	return (
		<div className="live-note" role={spoken ? "status" : undefined}>
			<span key={note}>{note}</span>
			{retry && (
				<Button ref={retryRef} variant="link" className="live-retry" busy={retryBusy} onClick={onRetry}>
					{liveRetry}
				</Button>
			)}
		</div>
	);
}
