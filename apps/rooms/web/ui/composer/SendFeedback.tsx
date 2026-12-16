// What a message box says of its sends: the refusal of the last one, beside
// it, and the words Rooms gave back into the box. A refusal of a send whose
// words came back already speaks for them, so the line about words given back
// leaves that send out while the refusal stands. Its mark stays, so the words
// still go again exactly as they went.
import { ActionFeedback } from "../ActionFeedback.tsx";
import { activeRefusal } from "../admission_feedback.ts";
import { useRoomsState } from "../hooks.ts";
import { ReturnedNotice, type Shown } from "./ReturnedNotice.tsx";

/** The feedback of the box whose sends `action` names, whose draft the
 * session keeps as `id` and the box shows as `draft`. */
export function SendFeedback({ action, id, draft }: { action: string; id: string | null; draft: Shown }) {
	const reported = useRoomsState((state) => activeRefusal(state.actionRefusals, action)?.operation);
	return (
		<>
			<ActionFeedback action={action} />
			<ReturnedNotice id={id} draft={draft} reported={reported} />
		</>
	);
}
