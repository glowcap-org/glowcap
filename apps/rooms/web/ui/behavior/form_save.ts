// A form's save: one press, the refusal it met, and what a request to leave
// waits on while it runs.
import { useEffect } from "react";
import { type ActionView, useAsyncAction, withCleanup } from "./async_action.ts";
import { useCommitSettling } from "./commitment.tsx";
import { useLateRefusal } from "./late_refusal.ts";

/** Run `work` as the save of a form that registers `settling` with its change
 * group. A refusal keeps the form open to show it. `say` words one that lands
 * once the form has gone, or while `shown` is false for a card that stays
 * mounted closed. Such a card opens again without it. */
export function useFormSave<A extends unknown[]>(
	work: (...args: A) => Promise<string | void>,
	say: (why: string) => string,
	shown = true,
): { readonly save: ActionView<A>; settling(): Promise<boolean> | null } {
	const commit = useCommitSettling();
	const save = useAsyncAction(
		(_signal, ...args: A) => {
			commit.begin();
			let refused = true;
			return withCleanup(async () => {
				const why = await work(...args);
				refused = why != null && why !== "";
				return why;
			}, () => {
				commit.finish(refused);
			});
		},
		useLateRefusal(say),
		shown,
	);
	const { clear } = save;
	useEffect(() => {
		if (shown) clear();
	}, [clear, shown]);
	return { save, settling: commit.current };
}
