// The ways into the room a join card names. An open or moderated room can be
// watched without a name, and typing one adds joining beside that. A room this
// tab already watches is opened in place of being watched again. Any other act
// needs the button to itself.
//
// Join comes first, so Enter joins whenever there is a name to join with, and
// watches when there is not.

import type { Ref } from "react";
import {
	joinChooseAnotherName,
	joinConnect,
	joinConnecting,
	joinCreateRoom,
	joinCreating,
	joinJoining,
	joinJoinRoom,
	joinOpening,
	joinOpenRoom,
	joinReadOnlySession,
	joinStopConnecting,
	joinStopCreating,
	joinStopJoining,
	joinStopOpening,
	joinWatchRoom,
} from "../../../lib/text/join.ts";
import type { JoinAct } from "../state/joining/joining.ts";
import { useSessionPermission } from "../state/use_state.ts";
import { WorkingAction } from "../controls/WorkingAction.tsx";

/** The form field a press on Watch sends. */
export const WATCH_FIELD = "watch";

const ACTS: Record<JoinAct, { readonly label: string; readonly busy: string; readonly stop: string }> = {
	connect: { label: joinConnect, busy: joinConnecting, stop: joinStopConnecting },
	create: { label: joinCreateRoom, busy: joinCreating, stop: joinStopCreating },
	join: { label: joinJoinRoom, busy: joinJoining, stop: joinStopJoining },
	open: { label: joinOpenRoom, busy: joinOpening, stop: joinStopOpening },
};

export function JoinActs({ act, ways, running, nameTaken, held, waiting, leading, onStop }: {
	act: JoinAct;
	/** Which of the two the card offers. */
	ways: "act" | "watch" | "both";
	/** The one under way. */
	running: "act" | "watch" | null;
	nameTaken: boolean;
	/** The room is already in this tab. */
	held: boolean;
	/** The directory asked for a wait that is not over. */
	waiting: boolean;
	/** The button that stands for the card. */
	leading: Ref<HTMLButtonElement>;
	onStop: () => void;
}) {
	const canInteract = useSessionPermission("interactWorkspace");
	const { label, busy, stop } = ACTS[act];
	const acts = ways !== "watch";
	const watches = ways !== "act";
	return (
		<div className="join-acts" data-ways={ways}>
			<div className="join-act" inert={!acts}>
				<WorkingAction
					// A button nobody sees must not be the one Enter presses.
					type={acts ? "submit" : "button"}
					id="joinBtn"
					ref={acts ? leading : undefined}
					size="large"
					block
					busy={running === "act"}
					busyLabel={busy}
					disabled={!canInteract || nameTaken || running === "watch"}
					aria-disabled={(waiting && act !== "open") || undefined}
					stopId="joinStop"
					stopLabel={stop}
					onStop={onStop}
				>
					{!canInteract ? joinReadOnlySession : nameTaken ? joinChooseAnotherName : label}
				</WorkingAction>
			</div>
			<div className="join-act" inert={!watches}>
				<WorkingAction
					type={watches ? "submit" : "button"}
					id="watchBtn"
					name={WATCH_FIELD}
					value="on"
					ref={acts ? undefined : leading}
					variant={acts ? "quiet" : "primary"}
					size="large"
					block
					busy={running === "watch"}
					busyLabel={joinOpening}
					disabled={!canInteract || running === "act"}
					aria-disabled={(waiting && !held) || undefined}
					stopId="watchStop"
					stopLabel={joinStopOpening}
					onStop={onStop}
				>
					{!canInteract ? joinReadOnlySession : held ? joinOpenRoom : joinWatchRoom}
				</WorkingAction>
			</div>
		</div>
	);
}
