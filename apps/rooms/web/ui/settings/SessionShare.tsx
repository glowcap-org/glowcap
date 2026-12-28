// Sharing the session this browser keeps: a line beside what the session
// holds, and the question that says how long the link lasts. Once shared, the
// link takes the line's place in the same well.

import { useState } from "react";
import { sessionKeepLocal, sessionShareLabel, sessionShareSay } from "../../../lib/text/settings_panels.ts";
import { sessionMoveThis, sessionShareAsk } from "../../../lib/text/session_settings.ts";
import { serverNeedLink } from "../../../lib/text/session.ts";
import { sessionMoveRefused } from "../../../lib/text/controls.ts";
import { useAsyncAction } from "../async_action.ts";
import { useCommitments, useConfirmedAct } from "../commitment.tsx";
import { Confirm } from "../Confirm.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { EntryAct } from "../EntryAct.tsx";
import { useServerGate } from "../hooks.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { Said } from "../Said.tsx";

export function SessionShare() {
	const browser = useRoomsBrowser();
	const serverGate = useServerGate();
	const commitments = useCommitments();
	const confirmed = useConfirmedAct();
	const [asking, setAsking] = useState(false);
	const share = useAsyncAction(() => browser.shareRoomsSession(), useLateRefusal(sessionMoveRefused));
	if (!asking) {
		return (
			<EntryAct
				name={sessionMoveThis}
				id="sessionShareAsk"
				act={sessionShareAsk}
				// The link sharing makes leads to this browser, which people reach
				// through its Rooms server, so the server comes first.
				onClick={() => {
					if (serverGate(serverNeedLink) != null) setAsking(true);
				}}
			/>
		);
	}
	return (
		<li className="entry">
			<Confirm
				label={sessionShareLabel}
				tone="primary"
				say={sessionShareSay}
				keep={sessionKeepLocal}
				commit={sessionShareLabel}
				busy={share.busy}
				waiting={confirmed.waiting}
				onKeep={() => {
					share.clear();
					confirmed.withdraw();
					setAsking(false);
				}}
				onCommit={() => commitments.request(() => share.run(), { act: confirmed.act })}
			/>
			{share.why !== "" && <Said kind="failure">{share.why}</Said>}
		</li>
	);
}
