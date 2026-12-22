import { dismissJoinRefusal, retryCountdown, retryJoin } from "../../../lib/text/admission.ts";
import { type RefObject, useLayoutEffect, useMemo, useRef, useState } from "react";
// A failed new selection still owns its target after the temporary row retires.
import { useActionCooldown } from "../ActionFeedback.tsx";
import { useAsyncAction } from "../async_action.ts";
import { Button } from "../Button.tsx";
import { IconButton } from "../IconButton.tsx";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import {
	dismissRefusedJoin,
	joinRefusalKeys,
	type JoinTarget,
	type RefusedJoin,
	standingRefusedJoins,
} from "../admission_feedback.ts";
import { refusedJoinName } from "../joining.ts";
import { Said } from "../Said.tsx";
/** The refused join the sidebar offers again. `onCard` is the join the card on
 * screen asks for, whose refusal is said there. */
export function JoinRefusal({ onCard }: { onCard: JoinTarget | null }) {
	const refused = useRoomsState((state) => state.refusedJoins);
	const conversations = useRoomsState((state) => state.convs);
	const projection = useRoomsProjection();
	const session = useRoomsSession();
	const browser = useRoomsBrowser();
	const row = useRef<HTMLLIElement>(null);
	const dismissed = useRef(false);
	// The room a retry is opening takes a row of its own while it is joined.
	// This one stays to show the retry running.
	const [retrying, setRetrying] = useState<RefusedJoin | null>(null);
	const latest = useMemo(() => {
		const shown = onCard === null ? null : joinRefusalKeys(onCard.directory, onCard.room)[1];
		return standingRefusedJoins({ refusedJoins: refused, convs: conversations })
			.findLast((join) => joinRefusalKeys(join.directory, join.room)[1] !== shown);
	}, [refused, conversations, onCard?.directory, onCard?.room]);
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
			key={joinRefusalKeys(entry.directory, entry.room)[1]}
			row={row}
			join={entry}
			onRetry={async () => {
				setRetrying(entry);
				try {
					// Operations is left only for a room that opened.
					if (await session.retryJoin(entry)) await browser.showActiveConversation(Promise.resolve());
				} finally {
					setRetrying(null);
				}
			}}
			onDismiss={() => {
				dismissed.current = true;
				dismissRefusedJoin(projection, entry);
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
	const waits = joinRefusalKeys(join.directory, join.room);
	const cooldown = useActionCooldown(waits);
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
			{/* One reason through the wait and after it, so it is announced once. */}
			<div className="action-feedback" data-timed>
				<Said kind="warning">{join.text}</Said>
				{cooldown > 0 && <i className="retry-countdown">{retryCountdown(cooldown)}</i>}
			</div>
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
