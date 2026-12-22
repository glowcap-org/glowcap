// What the join card was refused while the phone's list of rooms covered it.
// The sidebar's field asks through this card, so its answer can arrive with the
// card out of sight. The list offers a refused join itself, with its own retry.
// The rest is raised as a notice.
import { roomRefused } from "../../../lib/text/admission.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import {
	activeRefusal,
	failureNow,
	joinRefusalKeys,
	type JoinTarget,
	remaining,
	standingRefusedJoin,
} from "../admission_feedback.ts";
import { useRoomsProjection } from "../hooks.ts";
import { useSayLate } from "../late_refusal.ts";

/** Call it with each refusal: the card's own, or null for a wait, which is
 * filed under `target`. `target.name` is what the join is called. */
export function useSayJoinLate() {
	const projection = useRoomsProjection();
	const sayLate = useSayLate();
	return (refused: string | null, target: JoinTarget & { name: string }): void => {
		const say = (why: string) => roomRefused(target.name, why);
		if (refused !== null) return sayLate(refused, say);
		const state = projection.get();
		const wait = activeRefusal(state.actionRefusals, joinRefusalKeys(target.directory, target.room));
		if (wait == null || remaining(wait) === 0) return;
		if (standingRefusedJoin(state, target.directory, target.room) == null) {
			sayLate(refusalText(failureNow(wait)), say);
		}
	};
}
