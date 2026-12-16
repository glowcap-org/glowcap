// The failed leaves of memberships a row no longer holds, for as long as the
// session reports them: a removed room, directory, or direct conversation
// whose leave failed, or a changed one whose earlier membership did not end.
// The row no longer shows that membership, so this bar is where the person
// learns it may still stand. A leave the session still tries says so and
// offers to try it now. Several removed rooms of one directory share one
// line and one press (`leaveLines`). A leave the place refused for good says
// what may stay and offers only Dismiss, which takes the line away. Busy is
// the session's own, read from its answers under each leave's id, so every
// page and a reload show the same. A viewer who cannot change the workspace
// is told who can.

import { Button } from "../Button.tsx";
import { useAsyncAction } from "../async_action.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
import { type LeaveLine, leaveLines, leaveLinesSaid } from "../left_place.ts";
import { TextLine } from "../TextLine.tsx";
import { useTextArrival } from "../text_arrival.ts";
import {
	earlierLeaveRetry,
	leaveDismiss,
	leaveDismissing,
	leaveFailedBecause,
	leaveNotYours,
	leaveRetry,
	leaveRetrying,
} from "../../../lib/text/conversation.ts";

export function LeaveFailureNotice() {
	const leaves = useRoomsState((state) => state.leaveFailures);
	return leaveLines(leaves).map((line) => <LeaveFailureBar key={line.ids[0]} line={line} />);
}

function LeaveFailureBar({ line }: { line: LeaveLine }) {
	const { ids, leave } = line;
	const id = ids[0];
	const session = useRoomsSession();
	const permitted = useSessionPermission("interactWorkspace");
	const told = useRoomsState((state) => leaveLinesSaid(line, state));
	const busy = useRoomsState((state) => ids.some((each) => state.leaveBusy.has(each)));
	// The line's one press acts on every leave it tells, and says the first
	// refusal any of them meets.
	const press = useAsyncAction(async () => {
		const said = await Promise.all(
			ids.map((each) => leave.final ? session.dismissLeave(each) : session.retryLeave(each)),
		);
		return said.find((why) => why !== "") ?? "";
	});
	const said = leaveFailedBecause(told, press.why !== "" ? press.why : leave.why, !leave.final);
	const copy = useTextArrival<HTMLParagraphElement>(said);
	return (
		<div className="session-effect-notice session-link-notice" role="status" aria-live="polite">
			<p ref={copy}>{said}</p>
			{permitted
				? (
					<div className="actions">
						<Button
							id={leave.final ? `leaveDismiss-${id}` : `leaveRetry-${id}`}
							variant="quiet"
							busy={busy}
							busyLabel={leave.final ? leaveDismissing : leaveRetrying}
							onClick={() => {
								if (!busy) void press.run();
							}}
						>
							{leave.final ? leaveDismiss : leave.retired === "changed" ? earlierLeaveRetry : leaveRetry}
						</Button>
					</div>
				)
				: <TextLine reveal>{leaveNotYours(leave.final)}</TextLine>}
		</div>
	);
}
