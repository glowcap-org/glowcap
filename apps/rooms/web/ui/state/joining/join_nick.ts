// The join card's nickname answer: typed intent reconciled with directory and
// room evidence, including the authoritative refusal from an earlier attempt.

import type { DirId } from "../../rust/directory_id.ts";
import type { Conv } from "../chat/conversation.ts";
import type { RoomMemberState } from "../../../../lib/room/presence.ts";
import type { DirView } from "../rooms/directory.ts";
import { type NicknameAvailability, nicknameAvailability, type OwnNick } from "../../rust/application.ts";

export type JoinNicknameIntent =
	| { readonly kind: "exact"; readonly name: string }
	| { readonly kind: "automatic"; readonly base: string };
/** The name an act goes by in a directory. With none, the directory keeps the
 * one it has for its reader, and a room is entered to watch it. */
export type JoinName = JoinNicknameIntent | { readonly kind: "none" };

export interface JoinNickTarget {
	readonly directory: DirId;
	/** The pasted link, when the draft holds one. It names no room this tab can
	 * match, because a tab holds coordinates for its links and never their text.
	 * Without a link, the public room's folded name is identity inside its
	 * directory. */
	readonly link: string | null;
	readonly room: string;
}

/** What this tab can prove about a requested room nickname now.
 *
 * A live directory registration reserves its name across that directory, so
 * it proves a collision before this tab has the room. A room listing only
 * carries a count. Room-local knowledge comes from holding the exact room and
 * receiving its roster. The room still judges at submit time because either
 * reading can race another arrival. */
export function joinNickAvailability(
	nick: string,
	target: JoinNickTarget | null,
	ownNick: OwnNick | null,
	registeredNames: Iterable<string> | null,
	conversations: ReadonlyMap<string, Conv>,
	members: ReadonlyMap<string, ReadonlyMap<string, RoomMemberState>>,
): NicknameAvailability {
	if (nick === "" || target === null) return { kind: "unknown" };
	const directoryNames = registeredNames === null ? null : [...registeredNames];
	const room = target.link !== null
		? undefined
		: [...conversations.values()].find((candidate) =>
			candidate.type === "room" && candidate.membership.state === "joined" &&
			!candidate.held && candidate.dir === target.directory &&
			candidate.id.toLowerCase() === target.room.toLowerCase()
		);
	const roster = room === undefined ? undefined : members.get(room.key);
	// A joined room announces a roster containing this reader. Its absence is a
	// gap in what the page knows, not evidence that every name is free.
	const rosterNames = roster !== undefined && roster.size > 0 ? [...roster.keys()] : null;
	// The directory's actual grant proves this reader is the holder, and a
	// pending request may be the listed holder. Rust owns
	// collision folding and suffix policy; this adapter only selects which live
	// directory and room evidence describes the aimed destination.
	return nicknameAvailability(nick, ownNick, directoryNames, rosterNames);
}

/** The nickname choice `dir` holds, which Retry connection asks for again. */
export function heldNickname(dir: DirView): JoinNicknameIntent {
	return dir.requestedAllocation === "automatic"
		? { kind: "automatic", base: dir.requestedNick }
		: { kind: "exact", name: dir.requestedNick };
}

/** The nickname choice `name` makes on `dir`. Asking for no name, or for the
 * one it already knows the reader by, leaves their choice as it is. Any new
 * choice registers again, which replaces their seat in every room. */
export function nicknameChoice(dir: DirView | undefined, name: JoinName): JoinNicknameIntent {
	if (name.kind === "none") return dir == null ? { kind: "exact", name: "" } : heldNickname(dir);
	return dir != null && name.kind === "exact" && name.name !== "" && name.name === heldName(dir)
		? heldNickname(dir)
		: name;
}

/** The name `dir` knows this reader by, granted or still pending, or "". */
export function heldName(dir: DirView | undefined): string {
	return dir == null ? "" : dir.nick || dir.requestedNick;
}

/** This tab's own name on a directory, granted or still pending. */
export function ownJoinNick(dir: DirView | undefined): OwnNick | null {
	if (dir === undefined) return null;
	if (dir.nick !== "") return { granted: dir.nick };
	return dir.requestedNick === "" ? null : { requested: dir.requestedNick };
}
