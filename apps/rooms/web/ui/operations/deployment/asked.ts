// The review or request in hand, kept with the page's own state. The host can
// take minutes to answer a request, so leaving this address and coming back
// still says how it ended. A request that fails while no page shows this link, or
// while a phone's rooms list covers it, is a notice, whichever visit made it.
// What the host decided later is said on this page. A reader with no operator
// link asks for nothing, so there is nothing to keep.
import type { Interaction } from "../../state/operations/deployment.ts";
import { useCallback, useContext, useEffect } from "react";
import { SurfaceShown } from "../../behavior/async_action.ts";
import { useRoomsState, useRoomsStore } from "../../state/use_state.ts";
import { toast } from "../../state/view/chrome.ts";
import { resumed } from "./interaction.ts";

type Next = Interaction | ((current: Interaction) => Interaction);

export function useInteraction(selection: string | null): {
	readonly interaction: Interaction;
	readonly setInteraction: (next: Next) => void;
	readonly sayAway: (why: string) => void;
} {
	const store = useRoomsStore();
	const interaction = useRoomsState(({ deploymentAsked: held }) => held?.selection === selection ? held.at : null);
	const set = useCallback((next: Next) => {
		if (selection === null || store.get().opsSelections.operator !== selection) return;
		const { deploymentAsked: held } = store.get();
		const current = held?.selection === selection ? held.at : null;
		const at = typeof next === "function" ? next(current) : next;
		if (at !== current) store.set({ deploymentAsked: at === null ? null : { selection, at } });
	}, [store, selection]);
	const sayAway = useCallback((why: string) => {
		const { opsSelections, deploymentShown } = store.get();
		if (opsSelections.operator === selection && deploymentShown !== selection) toast(store, "failure", why);
	}, [store, selection]);
	useEffect(() => set(resumed), [set]);
	const surface = useContext(SurfaceShown);
	useEffect(() => {
		if (!surface) return;
		store.set({ deploymentShown: selection });
		return () => store.set({ deploymentShown: null });
	}, [store, selection, surface]);
	return { interaction, setInteraction: set, sayAway };
}
