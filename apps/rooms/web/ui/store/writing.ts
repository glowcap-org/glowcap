// Whether the reader can write in a conversation now.
import { type Conv, type DmConv } from "../conversation.ts";
import { directPeer } from "../directory.ts";
import { sessionPermits, type State } from "./projection.ts";
import { roomPlace } from "./rooms.ts";

/** Whether this direct line is being opened now, from its own composer or
 * from anywhere a direct message starts. */
export function directOpening(state: Pick<State, "opening">, conv: DmConv): boolean {
	const target = state.opening.get(null)?.target;
	return state.opening.has(conv.key) ||
		(target?.kind === "direct" && target.directory === conv.dir && target.peer === conv.id);
}

/** Whether the person this line was opened with is on its directory now. */
export function peerHere(state: Pick<State, "dirs">, conv: DmConv): boolean {
	return directPeer(state.dirs.get(conv.dir), conv.id, conv.peerRegistrationId) === "here";
}

/** Whether somebody else holds this peer's name in the directory now, so the
 * line no longer reaches who the name says. */
export function peerReplaced(state: Pick<State, "dirs">, conv: DmConv): boolean {
	const now = state.dirs.get(conv.dir)?.dmablePeers.get(conv.id.toLowerCase());
	return now != null && now.registrationId !== conv.peerRegistrationId;
}

/** Whether a line written in `conv` can go now: a message to a room or a
 * person, or a command to a directory. */
export function mayWrite(
	state: Pick<State, "managedAccess" | "dirs" | "members" | "opening">,
	conv: Conv,
): boolean {
	if (!sessionPermits(state, "interactWorkspace")) return false;
	switch (conv.type) {
		case "directory":
			return true;
		case "room":
			return roomPlace(state, conv) === "posts";
		case "dm":
			return conv.line.state === "live" && !directOpening(state, conv) && !peerReplaced(state, conv);
	}
}
