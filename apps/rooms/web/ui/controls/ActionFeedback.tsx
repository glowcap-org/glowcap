import { retryCountdown } from "../../../lib/text/admission.ts";
import { type ReactNode, useCallback, useSyncExternalStore } from "react";
import { type ActionRefusal, activeRefusal, type JoinTarget, remaining } from "../state/action_refusals.ts";
import { joinHeld, joinRefusalKeys } from "../state/joining/refused_joins.ts";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { Said } from "./Said.tsx";

/** Whether a refusal is said for `target`. One wait can cover a directory and
 * is said on one room's row. */
export function saidFor(refusal: ActionRefusal | undefined, target: JoinTarget | undefined): boolean {
	return target == null || (refusal?.target?.directory === target.directory &&
		refusal.target.room.toLowerCase() === target.room.toLowerCase());
}

/** A button and its explanation share one wait. Only the row that says
 * a directory's refusal follows its clock. The deadline stays with the act. */
export function useActionWait(action: string | readonly string[] | null, target?: JoinTarget) {
	const refusal = useRoomsState((state) => {
		if (action == null || state.actionRefusals.size === 0) return;
		const wait = activeRefusal(state.actionRefusals, action);
		return saidFor(wait, target) ? wait : undefined;
	});
	const seconds = () => remaining(refusal);
	const subscribe = useCallback((changed: () => void) => {
		const until = refusal?.until;
		if (until == null) return () => {};
		let timer: ReturnType<typeof setTimeout>;
		function schedule(deadline: number) {
			const left = deadline - performance.now();
			if (left <= 0) return;
			// Wake at the next change of the displayed second, including zero.
			timer = setTimeout(() => {
				schedule(deadline);
				changed();
			}, Math.ceil(left) % 1000 || 1000);
		}
		schedule(until);
		return () => clearTimeout(timer);
	}, [refusal]);
	return { refusal, seconds: useSyncExternalStore(subscribe, seconds, seconds) };
}

/** A refusal, with the seconds left on its wait. */
export function RefusalSaid({ text, seconds, timed }: {
	text: string;
	seconds: number;
	timed: boolean;
}) {
	return (
		<div className="action-feedback" data-timed={timed || undefined}>
			<Said kind="warning" copies>{text}</Said>
			{seconds > 0 && <i className="retry-countdown">{retryCountdown(seconds)}</i>}
		</div>
	);
}

export function ActionFeedback({ refusal, seconds }: ReturnType<typeof useActionWait>) {
	if (refusal == null || (refusal.dismissed && seconds === 0)) return null;
	return <RefusalSaid text={refusal.text} seconds={seconds} timed={refusal.until != null} />;
}

/** The wait on joining a room again, for the control that offers it. `said`
 * counts it down and `seconds` bars the press. One run into by another room of
 * the directory is said here once the press asks `holds`. */
export function useJoinWait(directory: string, room: string): {
	readonly seconds: number;
	readonly said: ReactNode;
	readonly holds: () => boolean;
} {
	const store = useRoomsStore();
	const target = { directory, room };
	const waits = joinRefusalKeys(directory, room);
	const wait = useActionWait(waits, target);
	return {
		seconds: wait.seconds,
		said: wait.seconds > 0 ? <ActionFeedback {...wait} /> : null,
		holds: () => joinHeld(store, directory, room) != null,
	};
}
