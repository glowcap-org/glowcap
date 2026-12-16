// Reconnection is an explicit gesture for one exact directory registration.
// It never resubmits an uncertain message or treats a reused name as identity.
//
// A closed direct line offers it twice: at the top of the conversation, where
// the line's story is told, and in the composer's send slot, where a reader
// who meant to write is already looking. Both read one attempt from
// the closed conversation, so a press in either place shows as waiting in
// both, and its refusal is said in both: at the top, and on the composer's
// status line. An opening the session reports retrying is busy on every page.
//
// The presses are drawn by a chunk of their own (`DirectReconnect.tsx`) that
// loads once a direct conversation is shown and draws nothing until then. Each
// place stays mounted while the line is open, so the press is already there
// when it closes. The attempt reaches the chunk as a prop, so
// the chunk shares no code with the session shell but what other chunks share.
import { lazy, type ReactNode, Suspense, useEffect, useMemo } from "react";
import { directReconnectPart } from "../../../lib/text/conversation.ts";
import { loadDirectReconnect } from "../chunks.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { put } from "../store/convs.ts";
import type { Conv, DmConv } from "../conversation.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { actionRefusal } from "../error_text.ts";

/** One conversation's reconnect: whether it is under way, why the last one was
 * refused (empty when it was not), and the press. */
export interface DirectAttempt {
	readonly busy: boolean;
	readonly why: string;
	reconnect(): void;
}

const IDLE = { busy: false, why: "" };

/** Direct conversation `conv`'s attempt, or an idle one for any other. */
export function useDirectAttempt(conv: Conv | null): DirectAttempt {
	const session = useRoomsSession();
	const projection = useRoomsProjection();
	const key = conv?.key;
	const attempt = conv?.type === "dm" ? conv.reconnectAttempt : undefined;
	const retrying = useRoomsState((state) => conv?.type === "dm" && state.membershipBusy.has(conv.persistId));
	// Every wait this press began, stopped when the press goes away.
	const stops = useMemo(() => new AbortController(), []);
	useEffect(() => () => stops.abort(), [stops]);
	const shown = attempt ?? IDLE;
	return {
		busy: shown.busy || retrying,
		why: shown.why,
		reconnect: () => {
			if (key == null) return;
			const row = projection.get().convs.get(key);
			const offered = row?.type === "dm" && (row.line === "closed" || row.openingUncertain === true);
			if (!offered || row.reconnectAttempt?.busy) return;
			if (projection.get().membershipBusy.has(row.persistId)) return;
			const pending: DmConv["reconnectAttempt"] = row.openingUncertain === true
				? { busy: true, why: "", opening: true }
				: { busy: true, why: "" };
			// The press is busy until the session answers. A retried opening is
			// answered by the membership report that settles it, which the line
			// already shows when the press settles.
			put(projection, { ...row, reconnectAttempt: pending });
			void actionRefusal(() => session.recoverDm(key, stops.signal)).then((why) => {
				const current = projection.get().convs.get(key);
				if (current?.type !== "dm" || current.reconnectAttempt !== pending) return;
				put(projection, { ...current, reconnectAttempt: why === "" ? undefined : { busy: false, why } });
			});
		},
	};
}

const Drawn = lazy(() => loadDirectReconnect().then((m) => ({ default: m.DirectReconnectView })));

/** A direct conversation's reconnect where it stands. With `send`, that is
 * the composer's send slot, which holds `send` for any other conversation and
 * while the press is not offered. Without it, the top of the conversation. */
export function DirectReconnect({ conv, send }: { conv: Conv | null; send?: ReactNode }) {
	const attempt = useDirectAttempt(conv);
	if (conv?.type !== "dm") return send;
	return (
		<ErrorBoundary part={directReconnectPart}>
			<Suspense fallback={send}>
				<Drawn conv={conv} attempt={attempt} send={send} />
			</Suspense>
		</ErrorBoundary>
	);
}
