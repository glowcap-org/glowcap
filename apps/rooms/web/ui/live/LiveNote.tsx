// The words a view says in place of a drawing or beside one: why nothing
// newer is drawn, and a way to ask again when asking may help.
import { Button } from "../Button.tsx";
import { liveRetry } from "../../../lib/text/live.ts";

export function LiveNote({ note, retry, onRetry }: { note: string; retry: boolean; onRetry: () => void }) {
	return (
		<div className="live-note">
			<span>{note}</span>
			{retry && <Button variant="link" className="live-retry" onClick={onRetry}>{liveRetry}</Button>}
		</div>
	);
}
