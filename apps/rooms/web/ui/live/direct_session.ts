// A direct session watch is read from the currently installed reciprocal
// inbox. Keep one read in flight for the displayed route.
import { useEffect, useLayoutEffect, useMemo, useState, useSyncExternalStore } from "react";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { noteTrouble } from "../store.ts";
import { managedSessionText as managedText } from "../../../lib/text/managed_session.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { conversationById } from "../session/managed/conversation_lookup.ts";
import { coordinate } from "../session/managed/model.ts";
import { revisionReadKey } from "../session/managed/reads.ts";
import type { ManagedRoomsSession } from "../session/managed/session.ts";
import type { Wanted } from "../session/managed/following.ts";
import { later } from "../session/managed/following.ts";
import { pollDirectThread } from "./direct_poll.ts";
import {
	directRecovery,
	type DirectRecoveryRead,
	type DirectRecoveryView,
	rebindDirectRecovery,
} from "./direct_recovery.ts";
import { useFollowing } from "./session_thread.ts";

const noSubscribe = () => () => {};

function selectedDirect(session: ManagedRoomsSession | null, conversation: string | undefined) {
	const row = conversationById(session?.current, conversation);
	if (row?.kind !== "direct" || row.access == null || row.inbox == null || row.source == null || row.closed) {
		return null;
	}
	if (!session?.permits("observeWorkspace")) return null;
	return row;
}

function routeOf(session: ManagedRoomsSession | null, conversation: string | undefined): string | null {
	const row = selectedDirect(session, conversation);
	return row == null ? null : JSON.stringify([row.access, row.inbox, row.source]);
}

export function useDirectSession(conversation: string | undefined): {
	route: string;
	generation: number;
	link: string | null | undefined;
	continued: readonly string[];
	recovery: { retry: (() => void) | null; pending: boolean } | null;
	recoveryCompleted: boolean;
} | null {
	const managed = useManagedSessionOrNull();
	const visible = useRoomsState((state) => state.visible);
	const projection = useRoomsProjection();
	const generationOf = () => managed?.link?.generation ?? 0;
	const generation = useSyncExternalStore(managed?.subscribe ?? noSubscribe, generationOf, generationOf);
	const currentRoute = () => routeOf(managed, conversation);
	const route = useSyncExternalStore(managed?.subscribe ?? noSubscribe, currentRoute, currentRoute);
	const [read, setRead] = useState<
		{ conversation: string; route: string; generation: number; link: string | null }
	>();
	const [continued, setContinued] = useState<DirectRecoveryView>();
	useLayoutEffect(() => {
		if (
			!visible || managed == null || route == null || conversation == null ||
			!managed.permits("interactWorkspace")
		) return;
		const row = selectedDirect(managed, conversation);
		if (row?.access == null || row.inbox == null) return;
		const { access, inbox } = row;
		const selected = () => generationOf() === generation && routeOf(managed, conversation) === route;
		const key = revisionReadKey("direct-continuation", route, String(generation));
		const recovery = directRecovery(
			() =>
				managed.reads.run(key, async () => {
					if (!selected()) throw new LocalRefusal("session-unread");
					const result = await managed.request((workspace) =>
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
			(phase, result) =>
				setContinued((prior) => {
					if (phase === "starting") {
						return rebindDirectRecovery(prior, route, generation, recovery.retry);
					}
					const previous = prior?.route === route && prior.generation === generation ? prior : null;
					const priorWatches = previous?.watches ?? [];
					// A fresh visibility check can keep a Retry control already on screen.
					const keepRetry = phase === "checking" &&
						(previous?.phase === "pending" || previous?.phase === "retry");
					return {
						route,
						generation,
						watches: result == null
							? priorWatches
							: result.retry
							? [...new Set([...priorWatches, ...result.watches])]
							: result.watches,
						phase: keepRetry ? "pending" : phase,
						retry: recovery.retry,
					};
				}),
			(error) => noteTrouble(projection, managedText.directSession, refusalText(error)),
		);
		recovery.start();
		return recovery.stop;
	}, [managed, conversation, route, generation, visible, projection]);

	useEffect(() => {
		if (!visible || managed == null || route == null || conversation == null) return;
		let current = true;
		const selected = () => current && generationOf() === generation && routeOf(managed, conversation) === route;
		const load = async () => {
			const link = await managed.reads.runWhenReady({ route, generation }, () => {
				const row = selectedDirect(managed, conversation);
				if (!selected() || row?.access == null) return Promise.reject(new LocalRefusal("session-unread"));
				const access = coordinate("directAccess", row.access);
				return managed.request((workspace) => workspace.directThreadPublication(access));
			});
			// A failed read leaves the last read for the same route usable.
			if (!selected()) return;
			setRead((was) =>
				was?.conversation === conversation && was.route === route && was.generation === generation &&
					was.link === link
					? was
					: { conversation, route, generation, link }
			);
		};
		const stop = pollDirectThread(
			load,
			later,
			(error) => noteTrouble(projection, managedText.directSession, refusalText(error)),
		);
		return () => {
			current = false;
			stop();
		};
	}, [managed, conversation, route, generation, visible, projection]);

	const accepted = read != null && read.conversation === conversation && read.route === route &&
			read.generation === generation
		? read
		: null;
	const link = accepted?.link;
	const wanted = useMemo<Wanted | null>(
		() => link == null ? null : { kind: THREAD_KIND, link, depth: "whole", under: [] },
		[link],
	);
	const follow = useFollowing(wanted);
	const ended = follow?.phase === "stopped" && (follow.stopped === "closed" || follow.stopped === "gone");
	const recovered = continued?.route === route && continued.generation === generation ? continued : undefined;
	const checking = recovered?.phase === "checking";
	const recoveryCompleted = recovered?.phase === "completed";
	const recovery = recovered == null || recovered.phase === "quiet" || recoveryCompleted ? null : {
		retry: checking ? null : recovered.retry,
		pending: recovered.phase !== "retry",
	};
	const watches = recovered?.watches ?? [];
	const hasRead = accepted != null || (recovery != null && !checking) || watches.length > 0;
	return route == null ? null : {
		route,
		generation,
		link: hasRead ? ended ? null : accepted?.link ?? null : undefined,
		continued: watches,
		recovery,
		recoveryCompleted,
	};
}
