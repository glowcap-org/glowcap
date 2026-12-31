// What leaving a conversation or a directory would lose. Every way to leave
// reads it here: the card says each loss, and the others leave at once when
// there is none.
import type { DirId } from "../../rust/directory_id.ts";
import type { State } from "../store.ts";
import { type Conv, peopleHere } from "./conversation.ts";
import { draftConv } from "./convs.ts";
import { holdsWork } from "./drafts.ts";
import { holdsUnsent, type Unsent } from "./unsent.ts";

type Leaving = Unsent & Pick<State, "waitingSends" | "convs" | "members" | "invites">;

export interface LeavingLosses {
	/** Something not sent. The session forgets the drafts it keeps for the
	 * conversation, and a message still waiting its turn is never sent. */
	readonly unsent: boolean;
	/** The room, for good. One is deleted once nobody is in it and no seat there
	 * is held for somebody who lost their connection. Anybody makes a public
	 * room the reader does not manage again by its name, so that is no loss. */
	readonly room: boolean;
	/** The way back into a private room that goes on without the reader. */
	readonly entry: boolean;
	/** The manager or moderator link of a room that goes on without them. */
	readonly authority: boolean;
	/** An invitation not answered yet. */
	readonly invitation: boolean;
}

function endsRoom(state: Leaving, conv: Conv): boolean {
	if (conv.type !== "room" || conv.membership.state !== "joined") return false;
	if (!conv.held && conv.managerToken == null) return false;
	const members = state.members.get(conv.key);
	// Until its roster arrives, nothing says the room is empty.
	return members != null && peopleHere(conv, members) <= 1;
}

function losses(state: Leaving, convs: readonly Conv[], invitation: boolean): LeavingLosses {
	const goesOn = convs.filter((conv) => conv.type === "room" && !endsRoom(state, conv));
	return {
		unsent: convs.some(({ key }) =>
			holdsUnsent(state, key, holdsWork) || [...state.waitingSends].some((waiting) => draftConv(waiting) === key)
		),
		room: convs.some((conv) => endsRoom(state, conv)),
		entry: goesOn.some((conv) => conv.type === "room" && conv.held),
		authority: goesOn.some((conv) =>
			conv.type === "room" && (conv.managerToken != null || conv.stewardToken != null)
		),
		invitation,
	};
}

/** What leaving the conversation `key` loses. */
export function leavingLoses(state: Leaving, key: string): LeavingLosses {
	const conv = state.convs.get(key);
	return losses(state, conv == null ? [] : [conv], false);
}

/** What leaving the directory `dir`, and everything open on it, loses. */
export function leavingLosesOn(state: Leaving, dir: DirId): LeavingLosses {
	return losses(
		state,
		[...state.convs.values()].filter((conv) => conv.dir === dir),
		state.invites.some((invite) => invite.dir === dir),
	);
}

/** Whether the reader is asked before they leave. */
export function leavingAsks(lost: LeavingLosses): boolean {
	return Object.values(lost).some(Boolean);
}
