// A blocked session keeps its reason visible until access changes. With no
// conversation open, its recovery step takes the place of the join form.
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { openSessionSettings, sessionAccessNext, sessionPausedSaid } from "../../../lib/text/page.ts";
import { Button } from "../controls/Button.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import { useAppActs } from "../state/app_acts.ts";
import { useRoomsState } from "../state/use_state.ts";

export function SessionPausedNotice({ card = false }: { card?: boolean }) {
	const status = useRoomsState((state) => state.access.status);
	const app = useAppActs();
	if (status === "active") return null;
	const reason = status === "paused" ? sessionPausedSaid : sessionNotices[status];
	if (card) {
		return (
			<div className="join-wrap">
				<section className="join session-paused-notice" aria-labelledby="sessionAccessReason">
					<div className="join-body" role="status">
						<h2 id="sessionAccessReason">{reason}</h2>
						<TextLine className="lead">{sessionAccessNext[status]}</TextLine>
					</div>
					<Button
						variant="quiet"
						onClick={() => {
							app.setSettingsTab("session");
							app.openSettings();
						}}
					>
						{openSessionSettings}
					</Button>
				</section>
			</div>
		);
	}
	return (
		<div className="session-effect-notice session-paused-notice" role="status">
			<TextLine className="">{reason} {sessionAccessNext[status]}</TextLine>
		</div>
	);
}
