// The × that leaves a conversation or a directory, on its row in the sidebar
// and beside its title. It leaves at once, unless that would lose something,
// and then its card opens and asks.
import { type ActionRun, useAsyncAction } from "../behavior/async_action.ts";
import { useLeavePage, usePageHolds } from "../behavior/commitment.tsx";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { useOpenModal } from "../behavior/modal.ts";
import { roomCalled } from "../content/text.ts";
import type { DirId } from "../rust/directory_id.ts";
import { useSessionActs } from "../session/acts.ts";
import { leavingAsks, leavingLoses, leavingLosesOn } from "../state/all.ts";
import { useAppActs } from "../state/app_acts.ts";
import type { SessionConv } from "../state/chat/conversation.ts";
import { standsIn } from "../state/operations/address.ts";
import { useRoomsStore } from "../state/use_state.ts";
import { closeDmRefused, leaveRefused } from "../../../lib/text/controls.ts";

/** A press of the ×. It takes the control pressed, where focus returns once
 * the card it opened has closed. */
export type Leaving = ActionRun<[opener: HTMLElement]>;

/** What a refused leave says away from its control. */
export function leaveConversationRefused(conv: SessionConv, why: string): string {
	return conv.type === "dm" ? closeDmRefused(conv.id, why) : leaveRefused(roomCalled(conv.id, conv.held), why);
}

/** `shown` is false where the control has no room to draw a refusal, which is
 * then a notice. */
export function useLeaveConversation(conv: SessionConv, shown = true): Leaving {
	const store = useRoomsStore();
	const app = useAppActs();
	const acts = useSessionActs();
	const openFrom = useOpenModal();
	const leavePage = useLeavePage();
	const pageHolds = usePageHolds();
	const { key } = conv;
	return useAsyncAction(
		async (_signal, opener) => {
			const here = standsIn(key, store.get().activeKey);
			if (!leavingAsks(leavingLoses(store.get(), key)) && !(here && pageHolds())) {
				return await acts.leaveConversation(key);
			}
			const ask = () => openFrom(opener, () => app.aboutConversation("about", true));
			if (here) return ask();
			leavePage(async () => {
				await app.showActiveConversation(acts.showConv(key));
				if (store.get().activeKey === key) ask();
			});
		},
		useLateRefusal((why) => leaveConversationRefused(conv, why)),
		shown,
	);
}

/** `name` is what the reader calls the directory. */
export function useLeaveDirectory(dir: DirId, name: string, shown = true): Leaving {
	const store = useRoomsStore();
	const app = useAppActs();
	const acts = useSessionActs();
	const openFrom = useOpenModal();
	const pageHolds = usePageHolds();
	return useAsyncAction(
		async (_signal, opener) => {
			const { activeKey, convs } = store.get();
			const here = activeKey != null && standsIn(activeKey, activeKey) && convs.get(activeKey)?.dir === dir;
			if (leavingAsks(leavingLosesOn(store.get(), dir)) || (here && pageHolds())) {
				return openFrom(opener, () => app.aboutDirectory(dir, true));
			}
			await acts.leaveDirectory(dir);
		},
		useLateRefusal((why) => leaveRefused(name, why)),
		shown,
	);
}
