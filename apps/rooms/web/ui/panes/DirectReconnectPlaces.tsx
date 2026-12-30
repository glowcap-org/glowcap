// Reconnection is an explicit gesture for one exact directory registration.
// It never resubmits an uncertain message or treats a reused name as identity.
//
// A closed direct line offers it twice: at the top of the conversation, where
// the line's story is told, and in the composer's send slot, where a reader
// who meant to write is already looking. Both read one attempt from
// the closed conversation, so a press in either place shows as waiting in
// both, and its refusal is said in both: at the top, and on the composer's
// status line.
//
// The presses are drawn by a chunk of their own (`DirectReconnect.tsx`) that
// loads once a direct conversation is shown and draws nothing until then. Each
// place stays mounted while the line is open, so the press is already there
// when it closes. The attempt reaches the chunk as a prop, so
// the chunk shares no code with the session shell but what other chunks share.
import { type ReactNode, Suspense, useLayoutEffect, useRef } from "react";
import { directReconnectRefused } from "../../../lib/text/controls.ts";
import { directReconnectPart } from "../../../lib/text/conversation.ts";
import { arriving, loadDirectReconnect } from "../chunks.ts";
import { useRoomsSession } from "../controller/session.ts";
import { directPeer } from "../directory.ts";
import { useRoomsProjection, useRoomsState, useSessionPermission } from "../hooks.ts";
import { toast } from "../store/chrome.ts";
import { put } from "../store/convs.ts";
import { type Conv, endedLine } from "../conversation.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { actionRefusal } from "../async_action.ts";
import { useSayLate } from "../late_refusal.ts";

/** What keeps a closed line from being reconnected now: its directory is not
 * connected, or lists no such registration, or the reader may not press. */
type DirectBar = "away" | "gone" | "permission" | null;

/** One conversation's reconnect: whether it is under way, why the last one was
 * refused (empty when it was not), what bars it, whether the press is offered,
 * and the press. */
export interface DirectAttempt {
	readonly busy: boolean;
	readonly why: string;
	readonly bar: DirectBar;
	readonly offered: boolean;
	reconnect(): void;
}

const IDLE = { busy: false, why: "" };

/** Direct conversation `conv`'s attempt, or an idle one for any other. A
 * refusal is a notice as well once the reader is on another conversation, or
 * while the phone's rooms list covers it. */
export function useDirectAttempt(conv: Conv | null): DirectAttempt {
	const session = useRoomsSession();
	const projection = useRoomsProjection();
	const key = conv?.key;
	const sayLate = useSayLate();
	const shown = useRef(key);
	useLayoutEffect(() => {
		shown.current = key;
	}, [key]);
	const dm = conv?.type === "dm" ? conv : null;
	const ended = dm == null ? null : endedLine(dm);
	const attempt = ended?.attempt ?? IDLE;
	const permitted = useSessionPermission("interactWorkspace");
	const reach = useRoomsState((state): DirectBar => {
		const dir = dm == null ? undefined : state.dirs.get(dm.dir);
		if (dm == null || dir?.session !== "connected") return "away";
		return directPeer(dir, dm.id, dm.peerRegistrationId) === "here" ? null : "gone";
	});
	// An opening with an unknown outcome is retried as it stands, and a press
	// under way waits for the directory, so neither needs the peer now.
	const bar = (ended?.state === "uncertain" || attempt.busy ? null : reach) ?? (permitted ? null : "permission");
	return {
		...attempt,
		bar,
		offered: ended != null && bar == null,
		reconnect: () => {
			if (key == null) return;
			const row = projection.get().convs.get(key);
			const line = row?.type === "dm" ? endedLine(row) : null;
			if (row?.type !== "dm" || line == null || line.attempt?.busy) return;
			const pending = { busy: true, why: "" };
			// A retried opening stays busy until the membership report changes,
			// which clears the press (`membershipStatus`).
			const retried = line.state === "uncertain";
			put(projection, { ...row, line: { ...line, attempt: pending } });
			void actionRefusal(() => session.recoverDm(key)).then((why) => {
				const current = projection.get().convs.get(key);
				if (current?.type !== "dm") return;
				const now = endedLine(current);
				if (now?.attempt !== pending || (retried && why === "")) return;
				const attempt = why === "" ? undefined : { busy: false, why };
				put(projection, { ...current, line: { ...now, attempt } });
				const said = (why: string) => directReconnectRefused(current.id, why);
				if (why !== "" && shown.current !== key) toast(projection, "failure", said(why));
				else sayLate(why, said);
			});
		},
	};
}

const Drawn = arriving(loadDirectReconnect, (module) => module.DirectReconnectView);

/** A direct conversation's reconnect where it stands. With `send`, that is
 * the composer's send slot, which holds `send` for any other conversation and
 * while the press is not offered. Without it, the top of the conversation. */
export function DirectReconnect({ conv, send }: { conv: Conv | null; send?: ReactNode }) {
	const attempt = useDirectAttempt(conv);
	if (conv?.type !== "dm") return send;
	return (
		<ErrorBoundary part={directReconnectPart} over={conv.key}>
			<Suspense fallback={send}>
				<Drawn conv={conv} attempt={attempt} send={send} />
			</Suspense>
		</ErrorBoundary>
	);
}
