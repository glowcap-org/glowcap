// The review or request in hand, kept with the page's own state. The host can
// take minutes to answer a request, so leaving this address and coming back
// still says how it ended.
import { useCallback, useEffect } from "react";
import { useRoomsProjection, useRoomsState } from "../../hooks.ts";
import { type Interaction, resumed } from "./interaction.ts";

type Next = Interaction | ((current: Interaction) => Interaction);

export function useInteraction(selection: string): readonly [Interaction, (next: Next) => void] {
	const projection = useRoomsProjection();
	const interaction = useRoomsState(({ deploymentAsked: held }) => held?.selection === selection ? held.at : null);
	const set = useCallback((next: Next) => {
		const { deploymentAsked: held } = projection.get();
		const current = held?.selection === selection ? held.at : null;
		const at = typeof next === "function" ? next(current) : next;
		if (at !== current) projection.set({ deploymentAsked: at === null ? null : { selection, at } });
	}, [projection, selection]);
	useEffect(() => set(resumed), [set]);
	return [interaction, set];
}
