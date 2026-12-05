// A direct session watch is read from the currently installed reciprocal
// inbox. Keep one read in flight for the displayed route.
import { useEffect, useMemo, useState, useSyncExternalStore } from "react";
import { THREAD_KIND } from "../../../lib/application_data.ts";
import { LocalRefusal, refusalText } from "../../../lib/text/failure.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { noteTrouble } from "../store.ts";
import { managedSessionText as managedText } from "../../../lib/text/managed_session.ts";
import { useManagedSessionOrNull } from "../session/managed/context.tsx";
import { conversationById } from "../session/managed/conversation_lookup.ts";
import { coordinate } from "../session/managed/model.ts";
import type { ManagedRoomsSession } from "../session/managed/session.ts";
import type { Wanted } from "../session/managed/following.ts";
import { later } from "../session/managed/following.ts";
import { pollDirectThread } from "./direct_poll.ts";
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

export function useDirectSession(conversation: string | undefined): { route: string; link: string | null } | null {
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
	return accepted == null ? null : { route: accepted.route, link: ended ? null : accepted.link };
}
