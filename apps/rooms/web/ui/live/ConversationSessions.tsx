// The composer's way into the agent sessions in its room or direct conversation.
import { Suspense, useEffect, useState, useSyncExternalStore } from "react";
import { arriving } from "../chunks.ts";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import { LocalRefusal } from "../../../lib/text/failure.ts";
import { liveSessionsPart } from "../../../lib/text/live_parts.ts";
import type { Conv } from "../conversation.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { useRoomsState } from "../hooks.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { coordinate } from "../session/managed/model.ts";
import { SessionRow, type StandingSession } from "./SessionRow.tsx";

const DirectConversationSessions = arriving(() => import("./DirectConversationSessions.tsx"));
export { newestTurns } from "./SessionRow.tsx";

const unsubscribe = () => () => {};
const noStanding: readonly StandingSession[] = [];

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
			// tolerant: the row draws what this seat last answered, and nothing
			// before its first answer. The next publication, link or seat reads again.
		});
		return () => {
			current = false;
		};
	}, [managed, id, seat, generation, revision]);
	return read?.id === id && read?.seat === seat && read?.generation === generation ? read?.rows : undefined;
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
