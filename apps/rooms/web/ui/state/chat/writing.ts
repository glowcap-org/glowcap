// Whether the reader can write in a conversation now.
import { type Conv, type DmConv } from "./conversation.ts";
import { directPeer, saidSession } from "../rooms/directory.ts";
import { sessionPermits, type State } from "../store.ts";
import { roomPlace } from "../rooms/rooms.ts";

/** Whether this direct line is being opened now, from its own composer or
 * from anywhere a direct message starts. */
export function directOpening(state: Pick<State, "opening">, conv: DmConv): boolean {
	const target = state.opening.get(null)?.target;
	return state.opening.has(conv.key) ||
		(target?.kind === "direct" && target.directory === conv.dir && target.peer === conv.id);
}

/** Whether the page shows the person this line was opened with as here. */
export function peerHere(state: Pick<State, "dirs">, conv: DmConv): boolean {
	const dir = state.dirs.get(conv.dir);
	return saidSession(dir) === "connected" && directPeer(dir, conv.id, conv.peerRegistrationId) === "here";
}

/** Whether this peer's name is held under another registration now, so asking
 * the directory for it would reach somebody else. */
export function peerReplaced(state: Pick<State, "dirs">, conv: DmConv): boolean {
	const now = state.dirs.get(conv.dir)?.dmablePeers.get(conv.id.toLowerCase());
	return now != null && now.registrationId !== conv.peerRegistrationId;
}

/** Where writing in a conversation stands.
 * - `open`: a line can go now, to a room or a person, or as a directory command.
 * - `closed`: none can until something changes, such as a press.
 * - `between`: Rooms is on its way to one of those by itself. */
export type WritingPhase = "open" | "closed" | "between";

export function writingPhase(
	state: Pick<State, "access" | "dirs" | "members" | "opening">,
	conv: Conv,
): WritingPhase {
	if (state.access.status === "outOfScope") return "between";
	if (!sessionPermits(state, "interactWorkspace")) return "closed";
	switch (conv.type) {
		case "directory":
			return "open";
		case "room": {
			const place = roomPlace(state, conv);
			return place === "posts" ? "open" : place === "joining" ? "between" : "closed";
		}
		case "dm":
			if (directOpening(state, conv)) return "between";
			// A live line reaches the person it was opened with, whoever holds
			// their name since. Only opening it again goes by the name.
			if (conv.line.state === "live") return "open";
			return conv.line.state === "introducing" && !peerReplaced(state, conv) ? "between" : "closed";
	}
}

/** Whether a line written in `conv` can go now. */
export function mayWrite(state: Parameters<typeof writingPhase>[0], conv: Conv): boolean {
	return writingPhase(state, conv) === "open";
}

/** Whether `conv` is expected to take lines once Rooms is in it. A read-only
 * seat never does, and a reader who only watches, or gave their name back, does
 * not until they join. */
export function headedToWrite(state: Pick<State, "dirs">, conv: Conv): boolean {
	if (conv.type !== "room") return true;
	const { membership } = conv;
	return conv.membershipKind !== "observer" && !(membership.state === "joining" && membership.watching) &&
		state.dirs.get(conv.dir)?.requestedNick !== "";
}
