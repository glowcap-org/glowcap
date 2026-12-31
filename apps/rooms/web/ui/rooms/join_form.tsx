// The join form's one state, for the two places that show it: the card, and the
// sidebar's room field beside it while the card is up.
//
// It stands around those two rather than in the page, so typing a room name
// redraws them and not the shell. While no card is up there is no form, and
// nothing is resolved.

import { createContext, type ReactNode, useContext, useMemo } from "react";
import { invariant } from "../../../lib/invariant.ts";
import { useRoomsController } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsState } from "../hooks.ts";
import {
	type DirectoryDestinationContext,
	directoryDestinationContext,
	type JoinAnswers,
	joinAnswers,
	type JoinResolution,
	resolveJoin,
} from "./joining.ts";
import { relayAway } from "../store/projection.ts";

interface JoinForm {
	/** Every field, with the evidence behind it. */
	readonly answers: JoinAnswers;
	/** What the directories and rooms this tab holds say about those answers. */
	readonly resolved: JoinResolution;
}

interface JoinPlace {
	/** What an address means here, which naming a room asks with or without a
	 * card up. */
	readonly destinations: DirectoryDestinationContext;
	/** Null while no join card is up. */
	readonly form: JoinForm | null;
}

const JoinPlaceContext = createContext<JoinPlace | null>(null);

/** `shown` is whether the join card is the workarea, which the page decides. */
export function JoinFormProvider({ shown, children }: { shown: boolean; children: ReactNode }) {
	const session = useRoomsSession();
	const { kind } = useRoomsController();
	const home = useRoomsState((state) => state.homeDirectory);
	const served = useRoomsState((state) => state.server?.directory ?? null);
	const serverAway = useRoomsState(({ relay }) => relayAway(relay));
	const dirs = useRoomsState((state) => state.dirs);
	const convs = useRoomsState((state) => shown ? state.convs : null);
	const reaching = useRoomsState((state) => state.reaching);
	const edits = useRoomsState((state) => state.edits);
	const remembered = useRoomsState((state) => state.remembered);
	const destinations = useMemo(
		() =>
			directoryDestinationContext(
				home == null ? null : { id: home, address: session.dirAddress(home) },
				served,
				session.directoryId,
				serverAway,
			),
		// The home address lives on the session, where React cannot see it move.
		// `dirs` and `kind` move when the session's directory list does, so they
		// are the invalidation key though the body does not read them.
		// oxlint-disable-next-line react/exhaustive-deps -- keyed on what moves the session's own directory list
		[session, home, served, serverAway, dirs, kind],
	);
	const form = useMemo(() => {
		if (convs == null) return null;
		const answers = joinAnswers(reaching, edits, remembered, destinations);
		return { answers, resolved: resolveJoin(answers, { convs, dirs }, destinations, session.directoryId) };
	}, [convs, dirs, reaching, edits, remembered, destinations, session]);
	const place = useMemo(() => ({ destinations, form }), [destinations, form]);
	return <JoinPlaceContext value={place}>{children}</JoinPlaceContext>;
}

export function useJoinPlace(): JoinPlace {
	const place = useContext(JoinPlaceContext);
	invariant(place != null, "rooms: the join form was requested outside its provider");
	return place;
}
