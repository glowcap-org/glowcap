// A fast turn can close before its conversation's session publishes. The
// standing session can open from that turn only if it lists the original line.
import { lazy, useContext, useMemo, useState } from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../../lib/application_data.ts";
import { sameName } from "../../../../lib/limits.ts";
import { parseThread, type Thread } from "../../../../lib/live/thread.ts";
import { loadLiveOpened } from "../../chunks.ts";
import { type Item, NO_HISTORY } from "../../conversation.ts";
import { useRoomsState } from "../../hooks.ts";
import { useOpenModal } from "../../modal.ts";
import { type ConversationPublications, ConversationSettingsContext } from "../../panes/conversation_settings.ts";
import type { Wanted } from "../../session/managed/following.ts";
import { LiveChip } from "../LiveChip.tsx";
import { type LivePlace, LivePlaceProvider, turnLink, useLivePlace } from "../place.ts";
import { useFollowing } from "../session_thread.ts";
import type { StandingSession } from "../SessionRow.tsx";
import { ThreadChip } from "../thread/ThreadParts.tsx";

const LiveOpened = lazy(loadLiveOpened);

export function publishedSession(
	publications: ConversationPublications | null | undefined,
	place: LivePlace | null,
	turn: Wanted | null | undefined,
) {
	if (place == null || place.thread !== undefined || publications?.conversation !== place.conv) return null;
	if (turn?.kind !== TRANSCRIPT_KIND || turn.under.length !== 0 || turn.link !== place.line) return null;
	const word = place.room == null ? null : place.lineThread;
	if (word === undefined) return null;
	return publications?.rows.find((row) =>
		row.kind === THREAD_KIND && row.word === word && sameName(row.nick, place.poster)
	) ?? null;
}

export function sessionListsTurn(
	thread: Thread,
	word: string | null,
	history: readonly Item[],
	link: string,
): boolean {
	return thread.word === word &&
		thread.turns.some((turn) =>
			turn.actLink === link && turn.line != null && turnLink(history, turn.line, word != null) === link
		);
}

export default function PublishedWithin({ turn }: { turn: Wanted | null | undefined }) {
	const place = useLivePlace();
	const publications = useContext(ConversationSettingsContext)?.publications;
	const publication = publishedSession(publications, place, turn);
	if (place?.line == null || place.conv == null || publication == null) return null;
	return <FollowPublished place={{ ...place, line: place.line, conv: place.conv }} publication={publication} />;
}

function FollowPublished({ place, publication }: {
	place: LivePlace & { conv: string; line: string };
	publication: StandingSession;
}) {
	const { link, word } = publication;
	const wanted = useMemo<Wanted>(() => ({ kind: THREAD_KIND, link, depth: "whole", under: [] }), [link]);
	const followed = useFollowing(wanted);
	const thread = followed?.phase === "following" ? parseThread(followed.copy.state) : null;
	const history = useRoomsState((state) => state.histories.get(place.conv) ?? NO_HISTORY);
	if (thread == null || !sessionListsTurn(thread, word, history, place.line)) return null;
	return (
		<ConfirmedWithin
			key={wanted.link}
			place={{ ...place, line: wanted.link, lineThread: undefined, thread: word }}
			wanted={wanted}
			thread={thread}
		/>
	);
}

function ConfirmedWithin({ place, wanted, thread }: { place: LivePlace; wanted: Wanted; thread: Thread }) {
	const [open, setOpen] = useState(false);
	const openFrom = useOpenModal();
	return (
		<LivePlaceProvider value={place}>
			<div className="live-within">
				<LiveChip onOpen={(opener) => openFrom(opener, () => setOpen(true))}>
					<ThreadChip value={thread} call={null} under={null} />
				</LiveChip>
				{open && <LiveOpened word={THREAD_KIND} whole={wanted} open onClose={() => setOpen(false)} />}
			</div>
		</LivePlaceProvider>
	);
}
