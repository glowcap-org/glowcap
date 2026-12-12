// One followed object as a view draws it: what the store holds of it, kept
// across a pause in following, read by its kind. The view is given the way to
// ask again, and its drawings the way to call a control over the hold that
// follows the object. A view that opens what was opened beneath its object
// gives its drawings the way to reach that too (`LiveOpened.tsx`).
import { useCallback, useMemo } from "react";
import { useFollowed } from "../hooks.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import { copyOf, type Followed, type Wanted } from "../session/managed/following.ts";
import { type Frame, frameOf } from "./frame.ts";
import { useKept } from "./kept.ts";
import type { LiveCall, LiveKind, LiveLineReading, LiveUnder } from "./kind.ts";

/** `wanted` followed while `on`, as a frame to draw. `wanted` keeps its
 * identity while it names the same object. `under` is how the drawings reach
 * what was opened beneath it, in a view that opens it. */
export function useFollowedFrame<Reading extends LiveLineReading>(
	kind: LiveKind<Reading>,
	wanted: Wanted,
	on: boolean,
	under: LiveUnder | null = null,
): { followed: Followed | null; frame: Frame<Reading>; retry: () => void } {
	const { following } = useManagedSession();
	const current = useFollowed(on ? wanted : null);
	const followed = useKept(current);
	const readOnly = current?.phase !== "following";
	const copy = copyOf(followed);
	const call = useMemo<LiveCall>(
		() => (control, verb, body) => following.call(wanted, copy, control, verb, body),
		[following, wanted, copy],
	);
	const beneath = useMemo<LiveUnder | null>(() => {
		const selected = copy?.children;
		return under == null || selected == null ? null : {
			...under,
			open: (opened, opener, turn, publicWatch) => under.open({ ...opened, selected }, opener, turn, publicWatch),
		};
	}, [under, copy]);
	const frame = useMemo(
		() => frameOf(kind, followed, call, beneath, readOnly),
		[kind, followed, call, beneath, readOnly],
	);
	const retry = useCallback(() => following.retry(wanted), [following, wanted]);
	return { followed, frame, retry };
}
