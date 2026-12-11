// The composer's way into a conversation's agent sessions. Most
// conversations hold no bot, so the chips' own code loads only once the
// conversation holds a bot's line that links a turn, and until then the page
// pays for the scan below alone.
import { lazy, Suspense, useEffect, useLayoutEffect, useState, useSyncExternalStore } from "react";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { THREAD_KIND, TRANSCRIPT_KIND } from "../../../lib/application_data.ts";
import { liveSessionsPart } from "../../../lib/text/live_parts.ts";
import { loadSessionChips } from "../chunks.ts";
import type { Conv } from "../conversation.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { useRoomsState } from "../hooks.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { coordinate } from "../session/managed/model.ts";
import type { State } from "../store/projection.ts";
import { livePlace } from "./place.ts";
import { useDirectSession } from "./direct_session.ts";

const SessionChips = lazy(loadSessionChips);
const ContinuedDirectTurn = lazy(() =>
	import("./ContinuedDirectTurn.tsx").then(({ ContinuedDirectTurn }) => ({
		default: ContinuedDirectTurn,
	}))
);
const ContinuedDirectNotice = lazy(() =>
	import("./ContinuedDirectTurn.tsx").then(({ ContinuedDirectNotice }) => ({
		default: ContinuedDirectNotice,
	}))
);

/** What `newestTurns` read from each history it was given. A history is
 * replaced whole when it changes, so the chips and the roster share one scan
 * of each. */
const scanned = new WeakMap<object, string>();

/** Each poster's newest turn in conversation `convKey`, from its agent lines
 * in the main stream and in threads alike, newest poster first, one per row
 * as the poster and the link the line carries, tab apart. A string, so the
 * row redraws only when one of them changes. */
export function newestTurns(state: Readonly<State>, convKey: string): string {
	const items = state.histories.get(convKey) ?? [];
	const known = scanned.get(items);
	if (known != null) return known;
	const seen = new Set<string>();
	const rows: string[] = [];
	for (let at = items.length - 1; at >= 0; at--) {
		const item = items[at];
		if (item.kind !== "chat" || item.withdrawn || item.links == null || seen.has(item.from.toLowerCase())) continue;
		const turn = item.links.find(([word]) => word === TRANSCRIPT_KIND);
		if (turn == null) continue;
		seen.add(item.from.toLowerCase());
		rows.push(`${item.from}\t${turn[1]}`);
	}
	const read = rows.join("\n");
	scanned.set(items, read);
	return read;
}

export interface StandingSession {
	word: string | null;
	author: string;
	nick: string;
	kind: string;
	link: string;
}

const unsubscribe = () => () => {};

/** Read through the seat we used to join this room, refreshing on its
 * publication notice, a restored session connection, or a fresh seat. */
function useStandingSessions(conversation: string) {
	const managed = useManagedSessionOrNull();
	const room = useRoomsState((state) => {
		const row = state.convs.get(conversation);
		return row?.type === "room" ? row : null;
	});
	const id = room?.persistId;
	const seat = room?.seat;
	const revision = room?.threadPublicationsRevision;
	const generationOf = () => managed?.link?.generation ?? 0;
	const generation = useSyncExternalStore(managed?.subscribe ?? unsubscribe, generationOf, generationOf);
	const [read, setRead] = useState<
		{ id: string; seat: NonNullable<typeof seat>; generation: number; rows: StandingSession[] }
	>();
	useEffect(() => {
		if (managed == null || id == null || seat == null) return;
		let current = true;
		const result = managed.reads.runWhenReady({ seat, generation, revision }, () => {
			if (!current || generationOf() !== generation) return Promise.reject(new LocalRefusal("session-unread"));
			return managed.request((workspace) => workspace.roomThreadPublications(coordinate("roomSeat", seat.key)));
		});
		void result.then((encoded) => {
			if (!current || typeof encoded !== "string") return;
			// The workspace binding serializes only validated publication rows.
			const rows: StandingSession[] = JSON.parse(encoded);
			setRead({ id, seat, generation, rows: rows.filter((row) => row.kind === THREAD_KIND) });
		}).catch(() => {
			// Keep the last successful read for this exact seat and attachment.
		});
		return () => {
			current = false;
		};
	}, [managed, id, seat, generation, revision]);
	return read?.id === id && read?.seat === seat && read?.generation === generation ? read?.rows : undefined;
}

/** The chips for `conv`'s agent sessions, which the main chat stands beside
 * its composer's send. A directory holds none. */
export function ConversationSessions({ conv, mobile }: { conv: Conv | null; mobile: boolean }) {
	const convKey = conv == null || conv.type === "directory" ? "" : conv.key;
	const inRoom = conv?.type === "room";
	const discovered = useStandingSessions(convKey);
	const direct = useDirectSession(conv?.type === "dm" ? conv.persistId : undefined);
	const continued = direct?.continued ?? [];
	const retry = direct?.retryContinuation;
	const standing = inRoom
		? discovered ?? []
		: direct == null || conv?.type !== "dm"
		? undefined
		: direct.link == null
		? []
		: [{ author: direct.route, word: null, kind: THREAD_KIND, nick: conv.id, link: direct.link }];
	const rows = useRoomsState((state) => standing != null ? "" : newestTurns(state, convKey));
	// Once loaded here the row also owns the record the reader opened. It
	// outlives the last listing and goes away on leaving this conversation.
	const available = standing == null ? rows !== "" : standing.length > 0;
	const [loaded, setLoaded] = useState<string | null>(null);
	useLayoutEffect(() => {
		setLoaded((last) => available || last === convKey ? convKey : null);
	}, [convKey, available]);
	if (!available && loaded !== convKey && continued.length === 0 && retry == null) return null;
	const room = conv == null ? null : livePlace("", conv).room;
	return (
		<ErrorBoundary part={liveSessionsPart}>
			<Suspense fallback={null}>
				{conv?.type === "dm" && continued.length > 0 && (
					<div className="live-sessions">
						<div className="live-continued-turns">
							{continued.map((link) => (
								<ContinuedDirectTurn
									key={link}
									link={link}
									poster={conv.id}
									conversation={convKey}
									mobile={mobile}
								/>
							))}
						</div>
					</div>
				)}
				{retry != null && <ContinuedDirectNotice retry={retry} />}
				<SessionChips
					key={convKey}
					rows={rows}
					standing={standing}
					conversation={convKey}
					room={room}
					mobile={mobile}
				/>
			</Suspense>
		</ErrorBoundary>
	);
}
