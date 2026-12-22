// Why the room the join card names was refused last. The sidebar leaves that
// room's refused join out while this card is up, so the card says it.
import { ActionFeedback, saidFor, useActionCooldown } from "../ActionFeedback.tsx";
import { activeRefusal, joinRefusalKeys, type JoinTarget, standingRefusedJoin } from "../admission_feedback.ts";
import { useRoomsState } from "../hooks.ts";
import { Said } from "../Said.tsx";

/** `answered` is true while the card tries again, or says a newer refusal. */
export function JoinFeedback({ target, answered }: { target: JoinTarget; answered: boolean }) {
	const keys = joinRefusalKeys(target.directory, target.room);
	const seconds = useActionCooldown(keys);
	const wait = useRoomsState((state) => activeRefusal(state.actionRefusals, keys));
	// A wait holds every room it covers while it runs. Once over, it speaks only
	// for the room it was said of.
	const waits = seconds > 0 || (wait != null && saidFor(wait, target));
	const kept = useRoomsState((state) => standingRefusedJoin(state, target.directory, target.room)?.text);
	if (waits) return <ActionFeedback action={keys} />;
	if (answered || kept == null) return null;
	return (
		<div className="action-feedback">
			<Said kind="warning">{kept}</Said>
		</div>
	);
}
