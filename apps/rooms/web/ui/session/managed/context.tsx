// The page supplies its actual managed viewer once, alongside presentation.
import { invariant } from "../../../../lib/invariant.ts";
import { createContext, useCallback, useContext, useMemo, useSyncExternalStore } from "react";
import { type Followed, keyOf, type Wanted } from "./following.ts";
import type { ManagedRoomsSession } from "./session.ts";

const Context = createContext<ManagedRoomsSession | null>(null);
export const ManagedSessionProvider = Context.Provider;
export function useManagedSession(): ManagedRoomsSession {
	const session = useContext(Context);
	invariant(session != null, "the managed workspace has not opened");
	return session;
}

/** The session's management of issued access, drawn again as it changes. */
export function useSessionManagement(): ManagedRoomsSession["management"] {
	const { management } = useManagedSession();
	useSyncExternalStore(management.subscribe, management.getVersion, management.getVersion);
	return management;
}

/** The managed workspace, or null on a page outside it. */
export function useManagedSessionOrNull(): ManagedRoomsSession | null {
	return useContext(Context);
}

/** The live object `wanted` names, followed for as long as the caller is
 * mounted with it. Null is the absence of a wish, and answers null, as does a
 * page outside the managed workspace, which has nothing to follow through. */
export function useFollowed(wanted: Wanted | null): Followed | null {
	const following = useManagedSessionOrNull()?.following;
	// One wish holds still while its key does, whichever object carries it.
	const key = wanted == null ? null : keyOf(wanted);
	// eslint-disable-next-line react-hooks/exhaustive-deps -- keyed on what the wish names, not the object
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
