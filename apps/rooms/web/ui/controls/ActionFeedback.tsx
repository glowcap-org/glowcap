import { retryCountdown } from "../../../lib/text/admission.ts";
import { type ReactNode, useEffect, useState } from "react";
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

/** Seconds left on an action's wait, or on the wait said for `target` alone. */
export function useActionCooldown(action: string | readonly string[], target?: JoinTarget): number {
	const refusal = activeRefusal(useRoomsState((state) => state.actionRefusals), action);
	const [now, setNow] = useState(() => performance.now());
	// A new wait is counted from its own arrival, before anything is drawn.
	const [counted, setCounted] = useState(refusal);
	if (counted !== refusal) {
		setCounted(refusal);
		setNow(performance.now());
	}
	useEffect(() => {
		if (refusal?.until == null) return;
		const timer = setInterval(() => {
			const now = performance.now();
			setNow(now);
			if (now >= refusal.until!) clearInterval(timer);
		}, 250);
		return () => clearInterval(timer);
	}, [refusal]);
	return saidFor(refusal, target) ? remaining(refusal, now) : 0;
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

export function ActionFeedback({ action, target }: {
	action: string | readonly string[];
	target?: JoinTarget;
}) {
	const refusal = activeRefusal(useRoomsState((state) => state.actionRefusals), action);
	const seconds = useActionCooldown(action);
	if (refusal == null || (refusal.dismissed && seconds === 0)) return null;
	if (!saidFor(refusal, target)) return null;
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
	const seconds = useActionCooldown(waits, target);
	return {
		seconds,
		said: seconds > 0 ? <ActionFeedback action={waits} target={target} /> : null,
		holds: () => joinHeld(store, directory, room) != null,
	};
}
