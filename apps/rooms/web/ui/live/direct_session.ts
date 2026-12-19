// A direct session watch is read from the currently installed reciprocal
// inbox. Keep one read in flight for the displayed route.
import { useEffect, useLayoutEffect, useMemo, useState, useSyncExternalStore } from "react";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { noteTrouble } from "../store.ts";
import { managedSessionText as managedText } from "../../../lib/text/managed_session.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { type DirectRoute, observeDirectRoute } from "../session/managed/direct_route.ts";
import { coordinate } from "../session/managed/model.ts";
import type { Wanted } from "../session/managed/following.ts";
import { later } from "../session/managed/following.ts";
import { pollDirectThread } from "./direct_poll.ts";
import {
	directRecovery,
	type DirectRecoveryRead,
	type DirectRecoveryView,
	updateDirectRecovery,
} from "./direct_recovery.ts";
import { useFollowing } from "./session_thread.ts";

const noSubscribe = () => () => {};

export function useDirectSession(conversation: string | undefined): {
	route: string;
	generation: number;
	link: string | null | undefined;
	continued: readonly string[] | undefined;
	recovery: { retry: (() => void) | null; pending: boolean } | null;
	recoveryCompleted: boolean;
} | null {
	const managed = useManagedSessionOrNull();
	const visible = useRoomsState((state) => state.visible);
	const projection = useRoomsProjection();
	const snapshot = useMemo(() => observeDirectRoute(managed, conversation), [managed, conversation]);
	const route = useSyncExternalStore(managed?.subscribe ?? noSubscribe, snapshot, snapshot);
	const [read, setRead] = useState<{ route: DirectRoute; link: string | null }>();
	const [continued, setContinued] = useState<DirectRecoveryView>();
	useLayoutEffect(() => {
		if (!visible || managed == null || route?.recovery == null) return;
		const { access, inbox, recovery: key } = route;
		const selected = () => snapshot() === route;
		const recovery = directRecovery(
			() =>
				managed.reads.run(key, async () => {
					if (!selected()) throw new LocalRefusal("session-unread");
					const result = await managed.requestNow((workspace) =>
						workspace.resumeDirectTurns(
							coordinate("directAccess", access),
							coordinate("directInbox", inbox),
						)
					);
					// The managed binding returns a validated JS object.
					return result as DirectRecoveryRead;
				}),
			selected,
			later,
			(phase, result) => setContinued((prior) => updateDirectRecovery(prior, key, recovery.retry, phase, result)),
			(error) => noteTrouble(projection, managedText.directSession, refusalText(error)),
		);
		recovery.start();
		return recovery.stop;
	}, [managed, snapshot, route, visible, projection]);

	useEffect(() => {
		if (!visible || managed == null || route == null) return;
		let current = true;
		const selected = () => current && snapshot() === route;
		const load = async () => {
			const link = await managed.reads.runWhenReady(route, () => {
				if (snapshot() !== route) return Promise.reject(new LocalRefusal("session-unread"));
				const access = coordinate("directAccess", route.access);
				return managed.requestNow((workspace) => workspace.directThreadPublication(access));
			});
			// A failed read leaves the last read for the same route usable.
			if (!selected()) return;
			setRead((was) => was?.route === route && was.link === link ? was : { route, link });
		};
		const stop = pollDirectThread(
			load,
			later,
			(error) => {
				if (selected()) noteTrouble(projection, managedText.directSession, refusalText(error));
			},
		);
		return () => {
			current = false;
			stop();
		};
	}, [managed, snapshot, route, visible, projection]);

	const accepted = read?.route === route ? read : null;
	const link = accepted?.link;
	const wanted = useMemo<Wanted | null>(
		() => link == null ? null : { kind: THREAD_KIND, link, depth: "whole", under: [] },
		[link],
	);
	const follow = useFollowing(wanted);
	const ended = follow?.phase === "stopped" && (follow.stopped === "closed" || follow.stopped === "gone");
	const recovered = continued?.owner === route?.recovery ? continued : undefined;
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
