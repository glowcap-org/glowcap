// Why the room the join card names was refused last. The sidebar leaves that
// room's refused join out while this card is up, so the card says it.
import { ActionFeedback } from "../ActionFeedback.tsx";
import { activeRefusal, joinRefusalKeys, type JoinTarget, standingRefusedJoin } from "../admission_feedback.ts";
import { useRoomsState } from "../hooks.ts";
import { Said } from "../Said.tsx";

/** `answered` is true while the card tries again, or says a newer refusal. */
export function JoinFeedback({ target, answered }: { target: JoinTarget; answered: boolean }) {
	const keys = joinRefusalKeys(target.directory, target.room);
	const waits = useRoomsState((state) => activeRefusal(state.actionRefusals, keys) != null);
	const kept = useRoomsState((state) => standingRefusedJoin(state, target.directory, target.room)?.text);
	if (waits || answered || kept == null) return <ActionFeedback action={keys} />;
	return (
		<div className="action-feedback">
			<Said kind="warning">{kept}</Said>
		</div>
	);
}
