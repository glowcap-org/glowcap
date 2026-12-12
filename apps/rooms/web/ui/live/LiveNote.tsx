// The words a view says in place of a drawing or beside one: why nothing
// newer is drawn, and a way to ask again when asking may help. The opened
// view tells a reader of its note as a status. A line's card keeps its note
// quiet, since one host going away would otherwise be told once per card.
import { Button } from "../Button.tsx";
import { liveRetry } from "../../../lib/text/live.ts";

export function LiveNote(
	{ note, retry, onRetry, spoken = false }: {
		note: string;
		retry: boolean;
		onRetry: () => void;
		/** Whether a reader is told of the note, as the opened view tells it. */
		spoken?: boolean;
	},
) {
	return (
		<div className="live-note" role={spoken ? "status" : undefined}>
			<span key={note}>{note}</span>
			{retry && <Button variant="link" className="live-retry" onClick={onRetry}>{liveRetry}</Button>}
		</div>
	);
}
