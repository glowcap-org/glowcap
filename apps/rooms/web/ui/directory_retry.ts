// The press that asks the session to register a held directory again, for
// every place that offers it: the directory's card, and a room whose way back
// waits on that directory's listing. A sent registration cannot be called
// back, so the press offers no Stop. It is busy from the press until the
// session answers it, on every page, and that is read from the session's
// answers alone.

import type { DirView } from "./directory.ts";
import { useAsyncAction } from "./async_action.ts";
import { useRoomsSession } from "./controller/session.ts";
import { useRoomsState } from "./hooks.ts";
import { heldNickname } from "./join_nick.ts";

/** `dir`'s retry press and whether the session is still answering it. With
 * no directory the press does nothing and is never busy. */
export function useDirectoryRetry(dir: DirView | undefined) {
	const session = useRoomsSession();
	const press = useAsyncAction((signal) =>
		dir == null ? Promise.resolve("") : session.reachDirectory(dir.address, heldNickname(dir), { signal })
	);
	const busy = useRoomsState((state) => dir != null && state.membershipBusy.has(dir.id));
	return { press, busy };
}
