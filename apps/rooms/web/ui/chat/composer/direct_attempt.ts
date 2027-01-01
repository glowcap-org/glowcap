// Reconnection is an explicit gesture for one exact directory registration.
// It never resubmits an uncertain message or treats a reused name as identity.
// The composer draws the press (`ComposerReconnect.tsx`). The attempt is kept on
// the closed conversation, so it outlasts a look at another one.
import { useLayoutEffect, useRef } from "react";
import { directReconnectRefused } from "../../../../lib/text/controls.ts";
import { directDirectoryAway, directPeerUnavailable } from "../../../../lib/text/direct_reconnect.ts";
import { useSessionActs } from "../../session/acts.ts";
import { directPeer, saidSession } from "../../state/rooms/directory.ts";
import { useRoomsState, useRoomsStore, useSessionPermission } from "../../state/use_state.ts";
import { toast } from "../../state/view/chrome.ts";
import { put } from "../../state/chat/convs.ts";
import { type Conv, endedLine } from "../../state/chat/conversation.ts";
import { actionRefusal } from "../../behavior/async_action.ts";
import { useSayLate } from "../../behavior/late_refusal.ts";

/** One conversation's reconnect: whether its line has `ended`, whether the press
 * is offered, barred until its directory answers or under way, and why there is
 * no press or the last was refused. */
export interface DirectAttempt {
	readonly ended: boolean;
	readonly offered: boolean;
	readonly waiting: boolean;
	readonly busy: boolean;
	readonly why: string;
	reconnect(): void;
}

const IDLE = { busy: false, why: "" };

/** Direct conversation `conv`'s attempt, or an idle one for any other. A
 * refusal is a notice as well once the reader is on another conversation, or
 * while the phone's rooms list covers it. */
export function useDirectAttempt(conv: Conv | null): DirectAttempt {
	const acts = useSessionActs();
	const store = useRoomsStore();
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
	const unreachable = useRoomsState((state): string => {
		const dir = dm == null ? undefined : state.dirs.get(dm.dir);
		if (dm == null || saidSession(dir) !== "connected") return directDirectoryAway;
		return directPeer(dir, dm.id, dm.peerRegistrationId) === "here" ? "" : directPeerUnavailable;
	});
	// An opening with an unknown outcome is retried as it stands, and a press
	// under way waits for the directory, so neither needs the peer now.
	const barred = ended == null || !permitted || ended.state === "uncertain" || attempt.busy ? "" : unreachable;
	const connected = useRoomsState((state) => dm != null && state.dirs.get(dm.dir)?.session === "connected");
	return {
		ended: ended != null,
		offered: ended != null && permitted && barred === "",
		waiting: ended?.state !== "uncertain" && !attempt.busy && !connected,
		busy: attempt.busy,
		why: barred || attempt.why,
		reconnect: () => {
			if (key == null) return;
			const row = store.get().convs.get(key);
			const line = row?.type === "dm" ? endedLine(row) : null;
			if (row?.type !== "dm" || line == null || line.attempt?.busy) return;
			const pending = { busy: true, why: "" };
			// A retried opening stays busy until the membership report changes,
			// which clears the press (`supervisionReport`).
			const retried = line.state === "uncertain";
			put(store, { ...row, line: { ...line, attempt: pending } });
			void actionRefusal(() => acts.recoverDm(key)).then((why) => {
				const current = store.get().convs.get(key);
				if (current?.type !== "dm") return;
				const now = endedLine(current);
				if (now?.attempt !== pending || (retried && why === "")) return;
				const attempt = why === "" ? undefined : { busy: false, why };
				put(store, { ...current, line: { ...now, attempt } });
				const said = (why: string) => directReconnectRefused(current.id, why);
				if (why !== "" && shown.current !== key) toast(store, "failure", said(why));
				else sayLate(why, said);
			});
		},
	};
}
