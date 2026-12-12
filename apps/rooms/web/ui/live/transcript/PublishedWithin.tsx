// A fast turn can close before its conversation's session publishes. The
// standing session can open from that turn only if it lists the original line.
import { useContext, useMemo, useSyncExternalStore } from "react";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../../lib/application_data.ts";
import { sameName } from "../../../../lib/limits.ts";
import { parseThread, type Thread } from "../../../../lib/live/thread.ts";
import { type Item, NO_HISTORY } from "../../conversation.ts";
import { useRoomsState } from "../../hooks.ts";
import { type ConversationPublications, ConversationSettingsContext } from "../../panes/conversation_settings.ts";
import { useManagedSessionOrNull } from "../../session/managed/context.tsx";
import { conversationById } from "../../session/managed/conversation_lookup.ts";
import type { Wanted } from "../../session/managed/following.ts";
import type { ManagedRoomsSession } from "../../session/managed/session.ts";
import { LiveChip } from "../LiveChip.tsx";
import { type LivePlace, LivePlaceProvider, turnLink, useLivePlace } from "../place.ts";
import { useFollowing } from "../session_thread.ts";
import type { StandingSession } from "../SessionRow.tsx";
import { ThreadChip } from "../thread/ThreadParts.tsx";

type LocatedLine = LivePlace & { conv: string; line: string };

interface PublishedRoute {
	readonly session: ManagedRoomsSession;
	readonly key: string;
}

export interface PublishedSelection {
	readonly place: LocatedLine;
	readonly wanted: Wanted;
	readonly turn: string;
	readonly route: PublishedRoute;
}

const noSubscribe = () => () => {};

export function usePublishedRoute(conversation: string): PublishedRoute | null {
	const session = useManagedSessionOrNull();
	const conv = useRoomsState((state) => state.convs.get(conversation));
	const keyOfRoute = () => {
		if (session == null || conv == null || !session.permits("observeWorkspace")) return null;
		const generation = session.link?.generation ?? 0;
		if (conv.type === "room") {
			return conv.seat == null ? null : JSON.stringify([generation, conv.persistId, conv.seat.key]);
		}
		if (conv.type !== "dm") return null;
		const row = conversationById(session.current, conv.persistId);
		if (row?.kind !== "direct" || row.closed || row.access == null || row.inbox == null || row.source == null) {
			return null;
		}
		return JSON.stringify([generation, conv.persistId, row.access, row.inbox, row.source]);
	};
	const key = useSyncExternalStore(session?.subscribe ?? noSubscribe, keyOfRoute, keyOfRoute);
	return session == null || key == null ? null : { session, key };
}

/** The open record owns its watch after the chip's original proof ages out. */
export function publishedSelectionAt(
	selected: PublishedSelection,
	turn: Wanted,
	place: LivePlace | null,
	route: PublishedRoute | null,
): PublishedSelection | null {
	return place?.conv === selected.place.conv && place.line === selected.turn && turn.link === selected.turn &&
			turn.kind === TRANSCRIPT_KIND && turn.under.length === 0 &&
			route?.session === selected.route.session && route.key === selected.route.key
		? selected
		: null;
}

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

type OpenPublication = (selected: PublishedSelection, opener: HTMLElement) => void;

export default function PublishedWithin({ turn, onOpen }: { turn: Wanted; onOpen: OpenPublication }) {
	const place = useLivePlace();
	const publications = useContext(ConversationSettingsContext)?.publications;
	const publication = publishedSession(publications, place, turn);
	if (place?.line == null || place.conv == null || publication == null) return null;
	return (
		<FollowPublished
			place={{ ...place, line: place.line, conv: place.conv }}
			publication={publication}
			onOpen={onOpen}
		/>
	);
}

function FollowPublished({ place, publication, onOpen }: {
	place: LocatedLine;
	publication: StandingSession;
	onOpen: OpenPublication;
}) {
	const { link, word } = publication;
	const wanted = useMemo<Wanted>(() => ({ kind: THREAD_KIND, link, depth: "whole", under: [] }), [link]);
	const route = usePublishedRoute(place.conv);
	const followed = useFollowing(wanted);
	const thread = followed?.phase === "following" ? parseThread(followed.copy.state) : null;
	const history = useRoomsState((state) => state.histories.get(place.conv) ?? NO_HISTORY);
	if (route == null || thread == null || !sessionListsTurn(thread, word, history, place.line)) return null;
	const selected = {
		place: { ...place, line: wanted.link, lineThread: undefined, thread: word },
		wanted,
		turn: place.line,
		route,
	};
	return (
		<LivePlaceProvider value={selected.place}>
			<div className="live-within">
				<LiveChip onOpen={(opener) => onOpen(selected, opener)}>
					<ThreadChip value={thread} call={null} under={null} />
				</LiveChip>
			</div>
		</LivePlaceProvider>
	);
}
