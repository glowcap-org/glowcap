// A failed new selection still owns its target after the temporary row retires.
import { dismissJoinRefusal, retryJoin } from "../../../lib/text/admission.ts";
import { type RefObject, useLayoutEffect, useMemo, useRef, useState } from "react";
import { RefusalSaid, useActionWait } from "../controls/ActionFeedback.tsx";
import { useAsyncAction, withCleanup } from "../behavior/async_action.ts";
import { useLeavePage } from "../behavior/commitment.tsx";
import { Button } from "../controls/Button.tsx";
import { IconButton } from "../controls/IconButton.tsx";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import {
	dismissRefusedJoin,
	joinRefusalKeys,
	type RefusedJoin,
	refusedJoinKey,
	standingRefusedJoins,
} from "../state/joining/refused_joins.ts";
import type { JoinTarget } from "../state/action_refusals.ts";
import { refusedJoinName } from "../state/joining/joining.ts";
/** The refused join the sidebar offers again. `onCard` is the join the card on
 * screen asks for, whose refusal is said there. */
export function RefusedJoinRow({ onCard }: { onCard: JoinTarget | null }) {
	const refused = useRoomsState((state) => state.refusedJoins);
	const conversations = useRoomsState((state) => state.convs);
	const store = useRoomsStore();
	const acts = useSessionActs();
	const app = useAppActs();
	const row = useRef<HTMLLIElement>(null);
	const dismissed = useRef(false);
	// The room a retry is opening takes a row of its own while it is joined.
	// This one stays to show the retry running.
	const [retrying, setRetrying] = useState<RefusedJoin | null>(null);
	const shown = onCard === null ? null : refusedJoinKey(onCard.directory, onCard.room);
	const latest = useMemo(
		() =>
			standingRefusedJoins({ refusedJoins: refused, convs: conversations })
				.findLast((join) => refusedJoinKey(join.directory, join.room) !== shown),
		[refused, conversations, shown],
	);
	const entry = retrying ?? latest;
	// The row takes its focused control with it, so the keyboard moves on to the
	// next refusal, or to the control that starts another join.
	useLayoutEffect(() => {
		if (!dismissed.current) return;
		dismissed.current = false;
		(row.current?.querySelector("button") ?? document.getElementById("newRoomBtn"))?.focus();
	}, [entry]);
	if (entry == null) return null;
	return (
		<JoinRefusalRow
			key={refusedJoinKey(entry.directory, entry.room)}
			row={row}
			join={entry}
			onRetry={async () => {
				setRetrying(entry);
				await withCleanup(() => app.showActiveConversation(acts.retryJoin(entry)), () => setRetrying(null));
			}}
			onDismiss={() => {
				dismissed.current = true;
				dismissRefusedJoin(store, entry);
			}}
		/>
	);
}

/** One refused join. It holds its own retry, so another room's refusal taking
 * its place is not drawn as already trying. */
function JoinRefusalRow({ row, join, onRetry, onDismiss }: {
	row: RefObject<HTMLLIElement | null>;
	join: RefusedJoin;
	onRetry: () => Promise<void>;
	onDismiss: () => void;
}) {
	const retry = useAsyncAction(onRetry);
	const leavePage = useLeavePage();
	const waits = joinRefusalKeys(join.directory, join.room);
	const { seconds: cooldown } = useActionWait(waits);
	const name = refusedJoinName(join);
	return (
		<li className="join-refusal-row" ref={row}>
			<div className="join-refusal-head">
				<span>{name}</span>
				<IconButton
					icon="close"
					label={dismissJoinRefusal(name)}
					size="small"
					variant="ghost"
					disabled={retry.busy}
					onClick={onDismiss}
				/>
			</div>
			{
				/* One reason through the wait and after it, so it is announced once.
			    Gone while the room is asked for again, so the same answer is seen
			    to be new. */
			}
			<RefusalSaid text={retry.busy ? "" : join.text} seconds={cooldown} timed />
			{
				/* Barred through a wait without `disabled`, which would drop the
			    keyboard of a reader whose retry met it. */
			}
			<Button
				aria-disabled={cooldown > 0 || undefined}
				busy={retry.busy}
				onClick={() => {
					if (cooldown === 0) leavePage(() => void retry.run());
				}}
			>
				{retryJoin}
			</Button>
		</li>
	);
}
