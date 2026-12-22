// What the join card was refused while the phone's list of rooms covered it.
// The sidebar's field asks through this card, so its answer can arrive with the
// card out of sight. The list offers a refused join itself, with its own retry.
// The rest is raised as a notice.
import { roomRefused } from "../../../lib/text/admission.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { activeRefusal, failureNow, joinRefusalKeys, remaining, standingRefusedJoin } from "../admission_feedback.ts";
import { useRoomsProjection } from "../hooks.ts";
import { useSayLate } from "../late_refusal.ts";

/** Call it with each answer: the card's own refusal, or null when it has none
 * and the wait it met, if any, is filed under `target`. */
export function useSayJoinLate() {
	const projection = useRoomsProjection();
	const sayLate = useSayLate();
	return (refused: string | null, target: { directory: string; room: string }, room: string): void => {
		const say = (why: string) => room === "" ? why : roomRefused(room, why);
		if (refused !== null) return sayLate(refused, say);
		const state = projection.get();
		const wait = activeRefusal(state.actionRefusals, joinRefusalKeys(target.directory, target.room));
		if (wait == null || remaining(wait) === 0) return;
		if (standingRefusedJoin(state, target.directory, target.room) == null) {
			sayLate(refusalText(failureNow(wait)), say);
		}
	};
}
