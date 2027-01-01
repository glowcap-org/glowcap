import type { RoomConv } from "../../state/chat/conversation.ts";
import type { RoomIntent } from "../model.ts";

function resolveRoomGrants(currentGrants: ReadonlySet<string>, row: RoomIntent): Set<string> {
	const grants = new Set(currentGrants);
	if (row.files != null) grants.add("files");
	else grants.delete("files");
	if (row.subject != null) grants.add("subject");
	else grants.delete("subject");
	if (row.moderator != null) grants.add("steward");
	else grants.delete("steward");
	return grants;
}

function sameGrants(left: ReadonlySet<string>, right: ReadonlySet<string>): boolean {
	if (left.size !== right.size) return false;
	for (const grant of left) {
		if (!right.has(grant)) return false;
	}
	return true;
}

/** Apply the room's saved presentation fields only when they have changed. */
export function changedRoomPresentation(
	conversation: RoomConv,
	row: RoomIntent,
	standing: string | null,
	standingPending: boolean,
): RoomConv | null {
	const grants = resolveRoomGrants(conversation.grants, row);
	const linkToken = row.access ?? undefined;
	const entrance = (row.access ?? row.accepted ?? row.publicEntry) != null;
	const managerToken = row.control ?? undefined;
	const membershipKind = row.seatKind ?? conversation.membershipKind;
	const audienceChanged = (conversation.audience?.length ?? 0) !== (row.audience?.length ?? 0) ||
		(row.audience?.some((name, at) => name !== conversation.audience?.[at]) ?? false);
	if (
		conversation.id === row.name && conversation.standing === standing &&
		conversation.standingPending === standingPending && !audienceChanged &&
		conversation.linkToken === linkToken && conversation.entrance === entrance &&
		conversation.membershipKind === membershipKind && conversation.managerToken === managerToken &&
		conversation.stewardToken === row.moderator &&
		conversation.publicationId === row.publication && sameGrants(conversation.grants, grants)
	) return null;
	return {
		...conversation,
		id: row.name,
		grants,
		standing,
		standingPending,
		audience: row.audience,
		membershipKind,
		linkToken,
		entrance,
		managerToken,
		stewardToken: row.moderator,
		publicationId: row.publication,
	};
}
