// The Rooms operator page: the lists an operator can change, the diagnostics
// beside them, and what each act on them leaves standing.
//
// Operator copy, so precision beats plainness here as it does in `ops.ts`. A
// reader is deciding whether to retire a session, a name, a room, or every
// one of a kind, and the sentence under the act says what goes and what
// stays.

import {
	filterTerms,
	type OperatorCategory,
	type OperatorFilter,
	type OperatorReferenceKind,
	operatorSearchHasWords,
} from "../operator/vocabulary.ts";

/** One reset scope: what it is about, the act, its full name, and its effect. */
export interface OperatorReset {
	readonly subject: string;
	/** The act, offered with an ellipsis and committed in full. */
	readonly act: string;
	readonly label: string;
	readonly effect: string;
	/** The answer once it went through. Nothing else on the row changes. */
	readonly done: string;
}

export const operatorResetLinks: OperatorReset = {
	subject: "Room entry links",
	act: "Revoke all",
	label: "Revoke all room entry links",
	effect: "Every current durable room entry link is permanently revoked.",
	done: "Every room entry link was revoked.",
};
export const operatorResetRegistrations: OperatorReset = {
	subject: "Nickname claims",
	act: "Reset",
	label: "Reset nickname claims",
	effect: "Every current nickname claim, voucher, inbox offer, and signaling route is retired.",
	done: "Every nickname claim was reset.",
};
export const operatorResetSessions: OperatorReset = {
	subject: "Other peer sessions",
	act: "Disconnect",
	label: "Disconnect other peer sessions",
	effect: "Every peer session except this operator connection is disconnected.",
	done: "Every other peer session was disconnected.",
};
const privateRoomsGo =
	"A private room is deleted with its messages unless somebody comes back to it within a few minutes.";
export const operatorResetRooms: OperatorReset = {
	subject: "Rooms",
	act: "Close all",
	label: "Close all rooms",
	effect: `Every current room closes, releasing its memberships and the live references it holds. ${privateRoomsGo}`,
	done: "Every room was closed.",
};
export const operatorResetRuntime: OperatorReset = {
	subject: "Directory runtime",
	act: "Reset",
	label: "Reset directory runtime",
	effect:
		`All rooms, other peer sessions, their nickname claims, and current trouble are retired. Durable room entry links, server identity, and the operator’s own connection and nickname remain. ${privateRoomsGo}`,
	done: "The directory runtime was reset.",
};
export const operatorResetAll: OperatorReset = {
	subject: "Rooms authority",
	act: "Factory reset",
	label: "Factory reset Rooms authority",
	effect:
		`The secret behind every room link is rotated. Active links, records of revoked links, and moderator and manager links are cleared. Then all rooms, other peer sessions, their nickname claims, and current trouble are retired. Server identity, the messages of public rooms nobody manages, and the operator’s own connection and nickname remain. A private room, or one that had a manager, is deleted with its messages unless whoever made it comes back within a few minutes. Revoked links stay revoked, and room names can mint unrelated new links.`,
	done: "Rooms authority was reset.",
};

/** The two chips on a room row: what kind of room it is, and how its origin
 * was proved. */
export const operatorRoomKind: Readonly<Record<string, string>> = {
	local: "local",
	private: "private",
	peered: "peered",
	"pending-peered": "pending",
	irc: "IRC",
};
export const operatorProofAuthenticated = "identity proved";
export const operatorProofSession = "session only";
export const operatorProofBridge = "through the bridge";

/** Ticking rows of a list. */
export const operatorChoiceLoading = "Loading the rest…";
/** After the list is read again and a row that was ticked is not there as it was. */
export const operatorChoiceDropped = "The list has changed, so some of your selection was cleared.";
/** What a list of rooms can be narrowed to, in the words its rows wear. */
export const operatorFilterKind = "Kind";
export const operatorFilterListed = "Listed";
export const operatorFilterLocal = "Local";
export const operatorFilterPrivate = "Private";
export const operatorFilterPeered = "Peered";
export const operatorFilterPending = "Pending";
export const operatorFilterIrc = "IRC";
export const operatorFilterMembers = "Members";
export const operatorFilterEmpty = "Empty";
export const operatorFilterOccupied = "With members";
/** A room another directory runs, whose members this one does not count. */
export const operatorFilterUncounted = "Not known here";
/** Said in the question when `occupied` of the `count` rooms asked about have
 * members in them. */
export function operatorChoiceMembers(occupied: number, count: number): string {
	if (count === 1) return "It has members in it now.";
	if (occupied === count) {
		return count === 2 ? "Both have members in them now." : `All ${count} have members in them now.`;
	}
	return occupied === 1
		? "1 of these rooms has members in it now."
		: `${occupied} of these rooms have members in them now.`;
}
export const operatorLoadMore = "Load more";
/** Where Load more would stand under a list at the most rows a page shows. */
export const operatorListFull = "This list is as long as the page shows. Search to find rows beyond it.";
/** A list with no rows while a search or a kind narrows it. Its own empty
 * sentence speaks for the whole directory, which a search does not show. */
export const operatorNothingMatches = "Nothing here matches.";
export const operatorLinksLead =
	"Anyone with one of these links can enter the room. Revoking a link stops every copy of it.";
export const operatorLinksEmpty = "No durable room entry links are active.";
/** A room by its label. A private room with none is told from the others by
 * the end of its key. */
export function operatorRoomNamed(label: string, key: string): string {
	return label || `Private room (${key.slice(-8)})`;
}
export const operatorRemoveAsk = "Remove…";
export const operatorRevokeAsk = "Revoke…";
export const operatorLinkRemoveEffect =
	"Copied links and references already in use stop opening this room. A later link for the same room will be new.";
export const operatorLinkRemove = "Revoke room entry link";
export const operatorLinksRetiring: MatchingWords = {
	ask: operatorRevokeAsk,
	matching: "Revoke matching room entry links",
	chosen: (count) => count === 1 ? "Revoke 1 room entry link" : `Revoke ${count} room entry links`,
	running: (done, left) => `Revoked ${done}, ${left} left`,
	done: (count) => count === 1 ? "Revoked 1 room entry link." : `Revoked ${count} room entry links.`,
	effect: (count) =>
		count === 1
			? operatorLinkRemoveEffect
			: "Copied links and references already in use stop opening those rooms. Later links for the same rooms will be new.",
};
export const operatorNamesEmpty = "No nicknames are registered.";
export const operatorYours = "yours";
export const operatorNickRemoveEffect =
	"The holder loses this name, its vouchers, inbox offers, and directory-routed reachability.";
export const operatorNickRemove = "Remove nickname claim";
export const operatorNamesRetiring: MatchingWords = {
	ask: operatorRemoveAsk,
	matching: "Remove matching nickname claims",
	chosen: (count) => count === 1 ? "Remove 1 nickname claim" : `Remove ${count} nickname claims`,
	running: (done, left) => `Removed ${done}, ${left} left`,
	done: (count) => count === 1 ? "Removed 1 nickname claim." : `Removed ${count} nickname claims.`,
	effect: (count) =>
		count === 1
			? operatorNickRemoveEffect
			: "Each holder loses that name, its vouchers, inbox offers, and directory-routed reachability.",
};
export const operatorSessionsLead = "Disconnecting someone ends their memberships and names here.";
export const operatorSessionsEmpty = "No peer sessions are connected.";
export const operatorUnnamedPeer = "Unnamed peer";
/** One session among several a name can hold, by the start of its id. */
export function operatorSessionNamed(name: string, id: string): string {
	return `${name} (${id.slice(0, 8)})`;
}
export const operatorDisconnectAsk = "Disconnect…";
export const operatorSessionDisconnectEffect =
	"The connection closes with every membership, publication, import, and export it owns.";
export const operatorSessionDisconnect = "Disconnect session";
export const operatorSessionsRetiring: MatchingWords = {
	ask: operatorDisconnectAsk,
	matching: "Disconnect matching peer sessions",
	chosen: (count) => count === 1 ? "Disconnect 1 peer session" : `Disconnect ${count} peer sessions`,
	running: (done, left) => `Disconnected ${done}, ${left} left`,
	done: (count) => count === 1 ? "Disconnected 1 peer session." : `Disconnected ${count} peer sessions.`,
	effect: (count) =>
		count === 1
			? operatorSessionDisconnectEffect
			: "Those connections close with every membership, publication, import, and export they own.",
};

/** Rooms and object capabilities: the application owners. */
export const operatorRoomsTitle = "Live rooms and connections";
export const operatorRoomsLead = "Each row is a room or connection the directory can close.";
export const operatorRoomsEmpty = "No rooms or connections are live.";
/** The act and its effect for one room owner, by kind of owner. */
export function operatorRoomRemoveAct(kind: string): { action: string; effect: string } {
	switch (kind) {
		case "peered":
			return {
				action: "Remove peered publication",
				effect:
					"The directory releases its retained room link and removes this exact publication. References already handed to members stay with those sessions.",
			};
		case "pending-peered":
			return {
				action: "Cancel pending publication",
				effect:
					"The unfinished connection to the other directory is cancelled and its room link is released. Anyone waiting on it is told it was refused.",
			};
		case "irc":
			return {
				action: "Part IRC bridge",
				effect:
					"The gateway retires every IRC seat, closes the bridge connection, and removes its room publication.",
			};
		default:
			return {
				action: "Close this room",
				effect:
					"Every membership and live reference held by this room is released. The peer sessions and any separately issued durable link remain.",
			};
	}
}
export function operatorRoomFrom(origin: string): string {
	return `from ${origin}`;
}
export function operatorRoomRetains(count: number): string {
	return `holds ${count} live reference${count === 1 ? "" : "s"}`;
}
/** Who is in a room. One with no name watches it. `more` says the server left
 * some members out. */
export function operatorRoomWith(members: readonly { nick: string; state: string }[], more: boolean): string {
	const named = members.map(({ nick, state }) =>
		nick === "" ? "someone watching" : state === "" ? nick : `${nick} (${state})`
	).join(", ");
	return more ? `with ${named}, and more` : `with ${named}`;
}
export const operatorRoomsRetiring: MatchingWords = {
	ask: "Close…",
	matching: "Close matching rooms and connections",
	chosen: (count) => count === 1 ? "Close 1 room or connection" : `Close ${count} rooms and connections`,
	running: (done, left) => `Closed ${done}, ${left} left`,
	done: (count) => count === 1 ? "Closed 1 room or connection." : `Closed ${count} rooms and connections.`,
	effect: (count) =>
		count === 1
			? "It closes and releases the memberships and links it holds."
			: "Each one closes and releases the memberships and links it holds.",
};

/** Room authority: every room the server owns with its manager and moderator links. */
export const operatorModerationTitle = "Rooms and their links";
export const operatorModerationLead =
	"Every room this server owns, including empty ones, with the links that stand for it. A room run by an IRC bridge has no manager link. Remove its bridge to remove the room. Peered rooms stay with their remote source.";
export const operatorModerationEmpty = "This server owns no rooms.";
/** The row's tags: which links stand for the room. */
export const operatorManagerPart = "Manager";
export const operatorModeratorPart = "Moderator";
export const operatorNoLinks = "No links";
/** The tag on a room an IRC bridge runs. */
export const operatorBridgedPart = "IRC";
export const operatorRoomLinksOpen = "Links…";
/** The card over the list for one room's two links. */
export function operatorRoomLinksCardTitle(title: string): string {
	return `Links for ${title}`;
}
export const operatorRoomLinksLead =
	"Whoever holds a link has its power. Copy one to hand it on, or revoke it to stop every copy.";
export const operatorManagerLinkTitle = "Manager link";
export const operatorManagerNoneHint = "No manager link stands for this room. Issue one to copy it.";
/** Said in place of the manager link on a room an IRC bridge runs. */
export const operatorBridgedManagerHint = "An IRC bridge runs this room, so it has no manager link.";
export const operatorModeratorLinkTitle = "Moderator link";
export const operatorModeratorNoneHint = "No moderator link stands for this room. Issue one to copy it.";
/** The one act that removes a room from this server entirely. */
export const operatorForgetRoomTitle = "Forget the room";
export const operatorForgetRoomHint =
	"Forgetting the room removes anyone in it, stops every link to it, drops its subject and kept messages, and frees its name.";
export const operatorForgetRoomAsk = "Forget room…";
export const operatorForgetRoom = "Forget room";
export const operatorForgetRetiring: RetiringWords = {
	ask: "Forget…",
	chosen: (count) => count === 1 ? "Forget 1 room" : `Forget ${count} rooms`,
	running: (done, left) => `Forgot ${done}, ${left} left`,
	done: (count) => count === 1 ? "Forgot 1 room." : `Forgot ${count} rooms.`,
	effect: (count) =>
		count === 1
			? operatorForgetRoomEffect
			: "Everyone in these rooms is removed, every copy of their links stops working at once, and their subjects and kept messages are gone. The names are free to use again.",
};
/** How many members, bots among them, are in a room now. */
export function operatorRoomMembers(count: number): string {
	return count === 0 ? "Empty" : count === 1 ? "1 member" : `${count} members`;
}
/** What an empty private room says while it waits for its people, with the
 * seconds it has left. */
export function operatorRoomExpires(seconds: number): string {
	return `Empty, deleted in ${Math.floor(seconds / 60)}:${String(seconds % 60).padStart(2, "0")}`;
}
export const operatorRoomExpiring = "Empty, being deleted";
export const operatorForgetRoomEffect =
	"Everyone in the room is removed, every copy of its links stops working at once, and its subject and kept messages are gone. The name is free to use again.";
export const operatorIssuing = "Issuing…";
export const operatorIssueManager = "Issue manager link";
export const operatorIssueModerator = "Issue moderator link";
export function operatorCopyManager(title: string): string {
	return `Copy ${title}’s room manager link`;
}
export function operatorCopyModerator(title: string): string {
	return `Copy ${title}’s room moderator link`;
}
export const operatorManagerRevoke = "Revoke manager link";
export const operatorManagerRevokeEffect =
	"Every copy of this room’s manager link stops working at once, including its maker’s. The room keeps its name, members and moderator link, and you can issue a new one here.";
export const operatorModeratorRevoke = "Revoke moderator link";
export const operatorModeratorRevokeEffect =
	"Every copy of this room’s moderator link stops working at once, even where it is in use. The room keeps its name, members and manager link, and you can issue a new one here.";

/** Directory trouble: the failures the directory reports. */
export const operatorTroubleTitle = "Directory trouble";
export const operatorTroubleLead =
	"Recent failures the directory reports. Clearing them changes no room, session, or saved history.";
export const operatorTroubleEmpty = "The directory has reported no trouble.";
export const operatorTroubleClearAsk = "Clear the list…";
export const operatorTroubleClearEffect =
	"Every row in this list is acknowledged and removed. New failures will still be recorded.";
export const operatorTroubleClear = "Clear directory trouble";

/** Reset and recovery. */
export const operatorResetTitle = "Reset and recovery";
export const operatorResetLead = "This operator connection and its nickname remain through every reset.";
export function operatorReferenceMember(member: string): string {
	return `member ${member}`;
}

export const opsSearchLabel = "Search everything this directory holds";
export const opsSearchPlaceholder = "Search this directory";
export const opsSearchClear = "Clear";
export const opsSweepKeep = "Keep them";

/** Retained references, on the operator page. */
export const referenceKindLabels: Readonly<Record<OperatorReferenceKind, string>> = {
	membership: "Room memberships",
	"foreign-room": "Peered rooms",
	"pending-peering": "Peerings being set up",
	registration: "Nickname claims",
	"offered-inbox": "Offered inboxes",
	signaling: "Signaling routes",
	"signal-exchange": "Signaling exchanges",
};
export const referencesTitle = "Retained references";
export const referencesLead =
	"Live connections this server is holding. Releasing one frees this server’s copy and leaves anyone else’s alone.";
export const referencesEmpty = "This server holds no independently releasable references.";
export function referencesShowOnly(label: string): string {
	return `Show only “${label}”`;
}
export const referenceReleaseEffect = "Frees this server’s copy only.";
export const referenceRelease = "Release this server’s copy";
export const referenceReleaseAsk = "Release…";
export const referencesRetiring: MatchingWords = {
	ask: referenceReleaseAsk,
	matching: "Release matching references",
	chosen: (count) => count === 1 ? "Release 1 reference" : `Release ${count} references`,
	running: (done, left) => `Released ${done}, ${left} left`,
	done: (count) => count === 1 ? "Released 1 reference." : `Released ${count} references.`,
	effect: (count) =>
		count === 1
			? "Only this server’s copy is released. Whoever else holds one can still use it."
			: "Only this server’s copies are released. Whoever else holds one can still use it.",
};

/** The operator search box, and what the lists below it count. */
export const operatorSearching = "Searching this directory…";
export const operatorSearchAll = "Search covers everything this directory holds.";
export function operatorSearchMatching(search: string): string {
	return `Every list below shows only what matches “${search}”.`;
}

/** What one list says of an act on many of its rows. */
export interface RetiringWords {
	/** The act on the rows ticked, beside how many there are. */
	readonly ask: string;
	/** The same act in full. */
	chosen(count: number): string;
	/** How many rows are gone, and how many are left. */
	running(done: number, left: number): string;
	done(count: number): string;
	/** What it costs, said once in the question. */
	effect(count: number): string;
}

/** The same, for a list whose rows also go by a search. */
export interface MatchingWords extends RetiringWords {
	/** The act on every row a search matches. */
	readonly matching: string;
}

/** An act over a list, and how far it got. */
export const sweepStop = "Stop";
export const sweepStopping = "Stopping…";

/** `count` is how many match as the question is asked. */
function sweepScope(category: OperatorCategory, { search, filter }: SweepInventory, count: number): string {
	const searched = operatorSearchHasWords(search);
	if (filterTerms(filter, category).length === 0) {
		return `This applies to every row matching “${search}”, which is ${count} right now.`;
	}
	return searched
		? `This applies to every row your filter keeps that matches “${search}”, which is ${count} right now.`
		: `This applies to every row your filter keeps, which is ${count} right now.`;
}
interface SweepInventory {
	readonly search: string;
	readonly filter: OperatorFilter;
}
export function sweepConfirmation(
	category: OperatorCategory,
	inventory: SweepInventory,
	count: number,
	effect: string,
): string {
	return `${
		sweepScope(category, inventory, count)
	} ${effect} Protected rows stay. Rows that start matching while this runs can go too.`;
}
export function sweepStopped(words: RetiringWords, retired: number): string {
	return `Stopped. ${words.done(retired)}`;
}
/** For a reader who left the page while rows were still going. */
export function sweepLeft(words: RetiringWords, retired: number, left: number): string {
	return `Stopped when you left the page. ${words.done(retired)} ${left} left.`;
}
/** `left` rows are still there, refused or not reached. */
export function sweepKept(firstRefusal: string, left: number): string {
	return left === 0 ? firstRefusal : `${left} left. ${firstRefusal}`;
}
/** All of it at once, for a reader who left the page while rows were going. */
export function sweepRefused(firstRefusal: string, words: RetiringWords, retired: number, left: number): string {
	return `${words.done(retired)} ${sweepKept(firstRefusal, left)}`;
}

export const operatorSweepSelectionChanged =
	"The operator selection changed. Review the inventory before starting another sweep.";
export const operatorSweepFilterRequired = "Choose a search or a filter before sweeping.";
/** For an act whose answer was lost with some rows already gone. */
export function operatorSweepUnsure(why: string): string {
	return `${why} Some of the rows may have gone. The list shows what is still here.`;
}
export const operatorSweepNoProgress = "Matching rows remain, but the last batch retired none.";
