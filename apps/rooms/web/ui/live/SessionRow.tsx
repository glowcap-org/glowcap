// Keep the session row mounted while its opened record belongs to this conversation.
import { useLayoutEffect, useState } from "react";
import { TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";
import { liveSessionsPart } from "../../../lib/text/live_parts.ts";
import { SessionWait } from "./line_places.tsx";
import { LatePart } from "../controls/Loading.tsx";
import { arriving, kept } from "../behavior/lazy.ts";
import type { Conv } from "../state/chat/conversation.ts";
import { useRoomsState } from "../state/use_state.ts";
import { type StandingSession, usePublishSessions } from "./published_sessions.tsx";
import type { State } from "../state/store.ts";
import { roomNameOf } from "./place.ts";

/** A conversation's agent session chips, once it holds a bot's turn. */
const loadSessionChips = kept(() => import("./SessionChips.tsx"));

const SessionChips = arriving(loadSessionChips, (module) => module.SessionChips);

/** What `newestTurns` read from each history it was given. A history is
 * replaced whole when it changes, so each is scanned once. */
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

export function SessionRow(
	{ conv, mobile, standing }: {
		conv: Conv;
		mobile: boolean;
		standing?: readonly StandingSession[];
	},
) {
	const rows = useRoomsState((state) => standing != null ? "" : newestTurns(state, conv.key));
	const available = standing == null ? rows !== "" : standing.length > 0;
	usePublishSessions(conv.key, standing);
	const [loaded, setLoaded] = useState<string | null>(null);
	useLayoutEffect(() => {
		setLoaded((last) => available || last === conv.key ? conv.key : null);
	}, [conv.key, available]);
	if (!available && loaded !== conv.key) return null;
	// Loading the chip list must leave an open record and its Escape handler mounted.
	return (
		<LatePart
			key={conv.key}
			what={liveSessionsPart}
			wait={available && <SessionWait />}
		>
			<SessionChips
				rows={rows}
				standing={standing}
				conversation={conv.key}
				room={roomNameOf(conv)}
				mobile={mobile}
			/>
		</LatePart>
	);
}
