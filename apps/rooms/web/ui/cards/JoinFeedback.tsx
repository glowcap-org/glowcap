// Why the room the join card names was refused last. The sidebar leaves that
// room's refused join out while this card is up, so the card says it.
import { RefusalSaid, saidFor, useActionCooldown } from "../controls/ActionFeedback.tsx";
import { activeRefusal, type JoinTarget } from "../state/action_refusals.ts";
import { joinRefusalKeys, standingRefusedJoin } from "../state/joining/refused_joins.ts";
import { useRoomsState } from "../state/use_state.ts";

/** `answered` is true while the card tries again, or says a newer refusal. */
export function JoinFeedback({ target, answered }: { target: JoinTarget; answered: boolean }) {
	const keys = joinRefusalKeys(target.directory, target.room);
	const seconds = useActionCooldown(keys);
	const wait = useRoomsState((state) => activeRefusal(state.actionRefusals, keys));
	const kept = useRoomsState((state) => standingRefusedJoin(state, target.directory, target.room)?.text);
	// A wait holds every room it covers while it runs. Once over, it speaks only
	// for the room it was said of, and only until something newer is said. The
	// words stay in one place as the wait ends, so they are not read out again.
	const over = kept ?? (wait != null && !wait.dismissed && saidFor(wait, target) ? wait.text : undefined);
	const said = seconds > 0 ? wait?.text : answered ? undefined : over;
	return said == null ? null : <RefusalSaid text={said} seconds={seconds} timed={wait?.until != null} />;
}
