// The composer's way into the agent sessions in its room or direct conversation.
import { Suspense, useEffect, useReducer, useSyncExternalStore } from "react";
import { arriving, kept } from "../behavior/lazy.ts";
import { THREAD_KIND } from "../../../lib/generated/application_data.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { liveSessionsPart } from "../../../lib/text/live_parts.ts";
import { type Conv, roomSeat } from "../state/chat/conversation.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { noSubscription, useRoomsState } from "../state/use_state.ts";
import { useSessionOrNull } from "../session/context.tsx";
import { coordinate } from "../session/model.ts";
import { SessionRow } from "./SessionRow.tsx";
import type { StandingSession } from "./published_sessions.tsx";

/** The list of a direct line's sessions, once its reader opens it. */
const loadDirectSessions = kept(() => import("./DirectConversationSessions.tsx"));

const DirectConversationSessions = arriving(loadDirectSessions, (module) => module.default);

const noStanding: readonly StandingSession[] = [];

/** What each room last answered, so one visited before draws its sessions at
 * once and not a moment after its lines. The latest rooms to answer are kept. */
const MAX_ANSWERED = 64;
const answered = new WeakMap<object, Map<string, readonly StandingSession[]>>();

/** Read through the seat we used to join this room, refreshing on its
 * publication notice, a restored session connection, or a fresh seat. */
function useStandingSessions(conversation: string) {
	const session = useSessionOrNull();
	const room = useRoomsState((state) => {
		const row = state.convs.get(conversation);
		return row?.type === "room" ? row : null;
	});
	const id = room?.persistId;
	const seat = room == null ? undefined : roomSeat(room);
	const revision = room?.threadPublicationsRevision;
	const generationOf = () => session?.link?.generation ?? 0;
	const generation = useSyncExternalStore(session?.subscribe ?? noSubscription, generationOf, generationOf);
	const [, redraw] = useReducer((answers: number) => answers + 1, 0);
	useEffect(() => {
		if (session == null || id == null || seat == null) return;
		let current = true;
		const result = session.reads.runWhenReady({ seat, generation, revision }, () => {
			if (!current || (session.link?.generation ?? 0) !== generation) {
				return Promise.reject(new LocalRefusal("session-unread"));
			}
			return session.request((workspace) => workspace.roomThreadPublications(coordinate("roomSeat", seat.key)));
		});
		void result.then((encoded) => {
			if (!current || typeof encoded !== "string") return;
			// The workspace binding serializes only validated publication rows.
			const standing: StandingSession[] = JSON.parse(encoded);
			const last = answered.get(session) ?? new Map<string, readonly StandingSession[]>();
			last.delete(id);
			last.set(id, standing.filter((row) => row.kind === THREAD_KIND));
			for (const oldest of last.keys()) {
				if (last.size <= MAX_ANSWERED) break;
				last.delete(oldest);
			}
			answered.set(session, last);
			redraw();
		}).catch(() => {
			// tolerant: the row draws what this room last answered, and nothing
			// before its first answer. The next publication, link or seat reads again.
		});
		return () => {
			current = false;
		};
	}, [session, id, seat, generation, revision]);
	// A room's sessions stand through a reconnect, until the new seat answers.
	// A room this session is no longer in shows none.
	if (id == null || session == null || room?.membership.state === "unavailable") return undefined;
	return answered.get(session)?.get(id);
}

function RoomConversationSessions({ conv, mobile }: { conv: Extract<Conv, { type: "room" }>; mobile: boolean }) {
	const standing = useStandingSessions(conv.key);
	return <SessionRow conv={conv} mobile={mobile} standing={standing ?? noStanding} />;
}

export function ConversationSessions({ conv, mobile }: { conv: Conv | null; mobile: boolean }) {
	if (conv == null || conv.type === "directory") return null;
	return (
		<ErrorBoundary key={conv.key} part={liveSessionsPart}>
			<Suspense fallback={null}>
				{conv.type === "dm"
					? <DirectConversationSessions conv={conv} mobile={mobile} />
					: <RoomConversationSessions conv={conv} mobile={mobile} />}
			</Suspense>
		</ErrorBoundary>
	);
}
