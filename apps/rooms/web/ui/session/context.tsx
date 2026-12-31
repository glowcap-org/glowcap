// The open session, for every part of the page under it.
import { invariant } from "../../../lib/invariant.ts";
import { createContext, useCallback, useContext, useMemo, useSyncExternalStore } from "react";
import { type Followed, keyOf, type Wanted } from "./following.ts";
import type { RoomsSession } from "./session.ts";

const Context = createContext<RoomsSession | null>(null);
export const SessionProvider = Context.Provider;
export function useSession(): RoomsSession {
	const session = useContext(Context);
	invariant(session != null, "the session has not opened");
	return session;
}

/** The session's management of issued access, drawn again as it changes. */
export function useSessionManagement(): RoomsSession["management"] {
	const { management } = useSession();
	useSyncExternalStore(management.subscribe, management.getVersion, management.getVersion);
	return management;
}

/** The open session, or null outside one. */
export function useSessionOrNull(): RoomsSession | null {
	return useContext(Context);
}

/** The live object `wanted` names, followed for as long as the caller is
 * mounted with it. Null is the absence of a wish, and answers null, as does a
 * page with no session open, which has nothing to follow through. */
export function useFollowed(wanted: Wanted | null): Followed | null {
	const following = useSessionOrNull()?.following;
	// One wish holds still while its key does, whichever object carries it.
	const key = wanted == null ? null : keyOf(wanted);
	// oxlint-disable-next-line react/exhaustive-deps -- keyed on what the wish names, not the object
	const stable = useMemo(() => wanted, [key]);
	const read = () => stable == null || following == null ? null : following.read(stable);
	return useSyncExternalStore(
		useCallback((changed: () => void) => {
			if (stable == null || following == null) return () => {};
			const give = following.want(stable);
			const unsubscribe = following.subscribe(stable, changed);
			return () => {
				unsubscribe();
				give();
			};
		}, [following, stable]),
		read,
		read,
	);
}
