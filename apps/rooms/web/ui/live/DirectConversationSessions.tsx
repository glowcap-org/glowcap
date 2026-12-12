// Read a direct conversation's session and recover any suspended questions
// only after the reader opens a DM.
import { useMemo } from "react";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import type { Conv } from "../conversation.ts";
import { ContinuedDirectNotice, ContinuedDirectTurn } from "./ContinuedDirectTurn.tsx";
import { useDirectSession } from "./direct_session.ts";
import { SessionRow } from "./SessionRow.tsx";

export default function DirectConversationSessions(
	{ conv, mobile }: { conv: Extract<Conv, { type: "dm" }>; mobile: boolean },
) {
	const direct = useDirectSession(conv.persistId);
	const route = direct?.route;
	const link = direct?.link;
	const standing = useMemo(() =>
		route == null ? undefined : link == null ? [] : [{
			author: route,
			word: null,
			kind: THREAD_KIND,
			nick: conv.id,
			link,
		}], [route, link, conv.id]);
	const continued = direct?.continued ?? [];
	const retry = direct?.retryContinuation;
	return (
		<SessionRow
			conv={conv}
			mobile={mobile}
			standing={standing}
			continued={
				<>
					{continued.length > 0 && (
						<div className="live-sessions">
							<div className="live-continued-turns">
								{continued.map((link) => (
									<ContinuedDirectTurn
										key={link}
										link={link}
										poster={conv.id}
										conversation={conv.key}
										mobile={mobile}
									/>
								))}
							</div>
						</div>
					)}
					{retry != null && <ContinuedDirectNotice retry={retry} />}
				</>
			}
		/>
	);
}
