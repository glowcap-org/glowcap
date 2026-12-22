import { dismissJoinRefusal, retryJoin } from "../../../lib/text/admission.ts";
import { type RefObject, useLayoutEffect, useMemo, useRef, useState } from "react";
// A failed new selection still owns its target after the temporary row retires.
import { ActionFeedback, useActionCooldown } from "../ActionFeedback.tsx";
import { useAsyncAction } from "../async_action.ts";
import { Button } from "../Button.tsx";
import { IconButton } from "../IconButton.tsx";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { useRoomsSession } from "../controller/session.ts";
import { type ActionRefusal, dismissRefusal, joinRefusalKeys, type JoinTarget } from "../admission_feedback.ts";
export function JoinRefusal() {
	const refusals = useRoomsState((state) => state.actionRefusals);
	const visible = useRoomsState((state) => state.activeKey != null);
	const conversations = useRoomsState((state) => state.convs);
	const projection = useRoomsProjection();
	const session = useRoomsSession();
	const row = useRef<HTMLLIElement>(null);
	const dismissed = useRef(false);
	// A retry takes its refusal away as it starts, and its row stays to show it
	// running.
	const [retrying, setRetrying] = useState<readonly [string, ActionRefusal] | null>(null);
	const latest = useMemo(() => {
		// Index each joined target once. Message projection must not search every
		// conversation again for every retained refusal.
		const joined = new Set<string>();
		for (const conversation of conversations.values()) {
			if (conversation.type === "room") joined.add(joinRefusalKeys(conversation.dir, conversation.id)[1]);
		}
		let latest;
		for (const candidate of refusals.entries()) {
			const { target, dismissed } = candidate[1];
			if (
				target != null && !dismissed && target.room !== "" &&
				!joined.has(joinRefusalKeys(target.directory, target.room)[1])
			) {
				latest = candidate;
			}
		}
		return latest;
	}, [refusals, conversations]);
	const entry = retrying ?? latest;
	// The row takes its focused control with it, so the keyboard moves on to the
	// next refusal, or to the control that starts another join.
	useLayoutEffect(() => {
		if (!dismissed.current) return;
		dismissed.current = false;
		(row.current?.querySelector("button") ?? document.getElementById("newRoomBtn"))?.focus();
	}, [entry]);
	if (!visible || entry == null) return null;
	const [action, refusal] = entry;
	return (
		<JoinRefusalRow
			key={action}
			row={row}
			action={action}
			target={refusal.target!}
			onRetry={async (target) => {
				setRetrying(entry);
				try {
					await session.retryJoin(target);
				} finally {
					setRetrying(null);
				}
			}}
			onDismiss={() => {
				dismissed.current = true;
				dismissRefusal(projection, action);
			}}
		/>
	);
}

/** One refused join. It holds its own retry, so another room's refusal taking
 * its place is not drawn as already trying. */
function JoinRefusalRow({ row, action, target, onRetry, onDismiss }: {
	row: RefObject<HTMLLIElement | null>;
	action: string;
	target: JoinTarget;
	onRetry: (target: JoinTarget) => Promise<void>;
	onDismiss: () => void;
}) {
	const retry = useAsyncAction(() => onRetry(target));
	const cooldown = useActionCooldown(action);
	return (
		<li className="join-refusal-row" ref={row}>
			<div className="join-refusal-head">
				<span>{target.room}</span>
				<IconButton
					icon="close"
					label={dismissJoinRefusal(target.room)}
					size="small"
					variant="ghost"
					disabled={retry.busy}
					onClick={onDismiss}
				/>
			</div>
			<ActionFeedback action={action} />
			<Button
				disabled={cooldown > 0}
				busy={retry.busy}
				onClick={() => void retry.run()}
			>
				{retryJoin}
			</Button>
		</li>
	);
}
