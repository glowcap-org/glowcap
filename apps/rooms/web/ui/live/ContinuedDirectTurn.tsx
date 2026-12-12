// A resumed DM has a turn watch of its own. It can open the pending question
// without looking up the old agent line or the old containing session.
import { lazy, useMemo, useState } from "react";
import { TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import { parseTranscript } from "../../../lib/live/transcript.ts";
import { liveDirectContinuationUnconfirmed, liveWaitingOnYou } from "../../../lib/text/live.ts";
import { useOpenModal } from "../modal.ts";
import { loadLiveOpened } from "../chunks.ts";
import { LiveNote } from "./LiveNote.tsx";
import { LivePlaceProvider, useLinePlace } from "./place.ts";
import { useFollowing } from "./session_thread.ts";
import { SessionChipView } from "./SessionStanding.tsx";
import { waitsOf } from "./transcript/waiting.ts";

const LiveOpened = lazy(loadLiveOpened);

export function ContinuedDirectNotice({ retry }: { retry: () => void }) {
	return <LiveNote note={liveDirectContinuationUnconfirmed} retry onRetry={retry} spoken />;
}

export function ContinuedDirectTurn(
	{ link, poster, conversation, mobile }: { link: string; poster: string; conversation: string; mobile: boolean },
) {
	const [open, setOpen] = useState(false);
	const openFrom = useOpenModal();
	const base = useLinePlace(poster, conversation, link);
	const place = useMemo(() => ({ ...base, thread: null }), [base]);
	const wanted = useMemo(() => ({ kind: TRANSCRIPT_KIND, link, depth: "whole" as const, under: [] }), [link]);
	const followed = useFollowing(wanted);
	const transcript = followed?.phase === "following" ? parseTranscript(followed.copy.state) : null;
	const pending = transcript != null && waitsOf(transcript, false)?.question === true;
	return (
		<LivePlaceProvider value={place}>
			{pending && (
				<SessionChipView
					poster={poster}
					room={null}
					mobile={mobile}
					standing={{ progress: "waiting", asks: true, said: null, context: null, waitsOn: liveWaitingOnYou }}
					onOpen={(opener) => openFrom(opener, () => setOpen(true))}
				/>
			)}
			{open && <LiveOpened word={TRANSCRIPT_KIND} whole={wanted} open={open} onClose={() => setOpen(false)} />}
		</LivePlaceProvider>
	);
}
