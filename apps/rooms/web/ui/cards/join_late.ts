// What the join card was refused while the phone's list of rooms covered it, or
// after the sidebar's field had moved the card to another room. That field asks
// through this card, so its answer can arrive with nowhere to stand. The list offers a refused join itself, with its own retry.
// The rest is raised as a notice.
import { roomRefused } from "../../../lib/text/admission.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { activeRefusal, failureNow, type JoinTarget, remaining } from "../state/action_refusals.ts";
import { joinRefusalKeys, standingRefusedJoin } from "../state/joining/refused_joins.ts";
import { useRoomsStore } from "../state/use_state.ts";
import { useSayLate } from "../behavior/late_refusal.ts";
import { toast } from "../state/view/chrome.ts";

/** Call it with each refusal: the card's own, or null for a wait, which is
 * filed under `target`. `target.name` is what the join is called. `moved` is
 * true once the card asks about something else. */
export function useSayJoinLate() {
	const store = useRoomsStore();
	const sayLate = useSayLate();
	return (refused: string | null, target: JoinTarget & { name: string }, moved: boolean): void => {
		const tell = (why: string) => {
			const say = (why: string) => roomRefused(target.name, why);
			if (moved) toast(store, "failure", say(why));
			else sayLate(why, say);
		};
		if (refused !== null) return tell(refused);
		const state = store.get();
		const wait = activeRefusal(state.actionRefusals, joinRefusalKeys(target.directory, target.room));
		if (wait == null || remaining(wait) === 0) return;
		if (standingRefusedJoin(state, target.directory, target.room) == null) {
			tell(refusalText(failureNow(wait)));
		}
	};
}
