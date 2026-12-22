import { retryCountdown } from "../../lib/text/admission.ts";
import { useEffect, useState } from "react";
import { type ActionRefusal, activeRefusal, remaining } from "./admission_feedback.ts";
import { useRoomsState } from "./hooks.ts";
import { Said } from "./Said.tsx";

type JoinTarget = NonNullable<ActionRefusal["target"]>;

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
	useEffect(() => {
		setNow(performance.now());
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

export function ActionFeedback({ action, target }: {
	action: string | readonly string[];
	target?: JoinTarget;
}) {
	const refusal = activeRefusal(useRoomsState((state) => state.actionRefusals), action);
	const seconds = useActionCooldown(action);
	if (refusal == null || (refusal.dismissed && seconds === 0)) return null;
	if (!saidFor(refusal, target)) return null;
	return (
		<div className="action-feedback" data-timed={refusal.until != null || undefined}>
			<Said kind="warning">{refusal.text}</Said>
			{seconds > 0 && <i className="retry-countdown">{retryCountdown(seconds)}</i>}
		</div>
	);
}
