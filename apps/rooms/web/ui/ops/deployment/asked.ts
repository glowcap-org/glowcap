// The review or request in hand, kept with the page's own state. The host can
// take minutes to answer a request, so leaving this address and coming back
// still says how it ended. A request that fails while no page shows this link, or
// while a phone's rooms list covers it, is a notice, whichever visit made it.
// What the host decided later is said on this page. A reader with no operator
// link asks for nothing, so there is nothing to keep.
import { useCallback, useContext, useEffect } from "react";
import { SurfaceShown } from "../../behavior/async_action.ts";
import { useRoomsProjection, useRoomsState } from "../../hooks.ts";
import { toast } from "../../store/chrome.ts";
import { type Interaction, resumed } from "./interaction.ts";

type Next = Interaction | ((current: Interaction) => Interaction);

export function useInteraction(selection: string | null): {
	readonly interaction: Interaction;
	readonly setInteraction: (next: Next) => void;
	readonly sayAway: (why: string) => void;
} {
	const projection = useRoomsProjection();
	const interaction = useRoomsState(({ deploymentAsked: held }) => held?.selection === selection ? held.at : null);
	const set = useCallback((next: Next) => {
		if (selection === null) return;
		const { deploymentAsked: held } = projection.get();
		const current = held?.selection === selection ? held.at : null;
		const at = typeof next === "function" ? next(current) : next;
		if (at !== current) projection.set({ deploymentAsked: at === null ? null : { selection, at } });
	}, [projection, selection]);
	const sayAway = useCallback((why: string) => {
		if (projection.get().deploymentShown !== selection) toast(projection, "failure", why);
	}, [projection, selection]);
	useEffect(() => set(resumed), [set]);
	const surface = useContext(SurfaceShown);
	useEffect(() => {
		if (!surface) return;
		projection.set({ deploymentShown: selection });
		return () => projection.set({ deploymentShown: null });
	}, [projection, selection, surface]);
	return { interaction, setInteraction: set, sayAway };
}
