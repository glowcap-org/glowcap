// A direct session watch is read from the currently installed reciprocal
// inbox. Keep one read in flight for the displayed route.
import { useEffect, useLayoutEffect, useMemo, useState, useSyncExternalStore } from "react";
import { realTimers } from "../browser/after_clock.ts";
import { THREAD_KIND } from "../../../lib/generated/application_data.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { noSubscription } from "../state/subscription.ts";
import { useRoomsState, useRoomsStore } from "../state/use_state.ts";
import { noteTrouble } from "../state/all.ts";
import { sessionNotices } from "../../../lib/text/session_notices.ts";
import { useFollowed, useSessionOrNull } from "../session/context.tsx";
import { type DirectRoute, observeDirectRoute } from "../session/rooms/direct_route.ts";
import { coordinate } from "../session/model.ts";
import type { Wanted } from "../session/following.ts";
import { pollDirectThread } from "./direct_poll.ts";
import {
	directRecovery,
	type DirectRecoveryRead,
	type DirectRecoveryView,
	updateDirectRecovery,
} from "./direct_recovery.ts";

export function useDirectSession(conversation: string | undefined): {
	route: string;
	generation: number;
	link: string | null | undefined;
	continued: readonly string[] | undefined;
	recovery: { retry: (() => void) | null; pending: boolean } | null;
	recoveryCompleted: boolean;
} | null {
	const session = useSessionOrNull();
	const visible = useRoomsState((state) => state.visible);
	const store = useRoomsStore();
	const snapshot = useMemo(() => observeDirectRoute(session, conversation), [session, conversation]);
	const route = useSyncExternalStore(session?.subscribe ?? noSubscription, snapshot, snapshot);
	const [read, setRead] = useState<{ route: DirectRoute; link: string | null }>();
	const [continued, setContinued] = useState<DirectRecoveryView>();
	useLayoutEffect(() => {
		if (!visible || session == null || route?.recovery == null) return;
		const { access, inbox, recovery: key } = route;
		const selected = () => snapshot() === route;
		const recovery = directRecovery(
			() =>
				session.reads.run(key, async () => {
					if (!selected()) throw new LocalRefusal("session-unread");
					const result = await session.requestNow((workspace) =>
						workspace.resumeDirectTurns(
							coordinate("directAccess", access),
							coordinate("directInbox", inbox),
						)
					);
					// The Rust binding returns a validated JS object.
					return result as DirectRecoveryRead;
				}),
			selected,
			realTimers,
			(phase, result) => setContinued((prior) => updateDirectRecovery(prior, key, recovery.retry, phase, result)),
			(error) => noteTrouble(store, sessionNotices.directSession, refusalText(error)),
		);
		recovery.start();
		return recovery.stop;
	}, [session, snapshot, route, visible, store]);

	useEffect(() => {
		if (!visible || session == null || route == null) return;
		let current = true;
		const selected = () => current && snapshot() === route;
		const load = async () => {
			const link = await session.reads.runWhenReady(route, () => {
				if (snapshot() !== route) return Promise.reject(new LocalRefusal("session-unread"));
				const access = coordinate("directAccess", route.access);
				return session.requestNow((workspace) => workspace.directThreadPublication(access));
			});
			// A failed read leaves the last read for the same route usable.
			if (!selected()) return;
			setRead((was) => was?.route === route && was.link === link ? was : { route, link });
		};
		const stop = pollDirectThread(
			load,
			realTimers,
			(error) => {
				if (selected()) noteTrouble(store, sessionNotices.directSession, refusalText(error));
			},
		);
		return () => {
			current = false;
			stop();
		};
	}, [session, snapshot, route, visible, store]);

	const accepted = read?.route === route ? read : null;
	const link = accepted?.link;
	const wanted = useMemo<Wanted | null>(
		() => link == null ? null : { kind: THREAD_KIND, link, depth: "whole", under: [] },
		[link],
	);
	const follow = useFollowed(wanted);
	const ended = follow?.phase === "stopped" && (follow.stopped === "closed" || follow.stopped === "gone");
	const recoveryOwner = route?.recovery;
	const recovered = continued != null && continued.owner === recoveryOwner ? continued : undefined;
	const checking = recovered?.phase === "checking";
	const recoveryCompleted = recovered?.phase === "completed";
	const recovery = recovered == null || recovered.phase === "quiet" || recoveryCompleted ? null : {
		retry: checking ? null : recovered.retry,
		pending: recovered.phase !== "retry",
	};
	const watches = recovered?.watches ?? [];
	const hasRead = accepted != null || (recovery != null && !checking) || watches.length > 0;
	return route == null ? null : {
		route: route.author,
		generation: route.generation,
		link: hasRead ? ended ? null : accepted?.link ?? null : undefined,
		continued: recovered?.watches,
		recovery,
		recoveryCompleted,
	};
}
