// What the session answers about a room's links, before the room's card has
// loaded. What the card itself says is in `room_authority.ts`.

import { managedAccessText } from "./managed_access.ts";

/** Why a link well, or `/link`, shows no link text: the page was opened under
 * an access that may not share links. Names the permission by its label. */
export const linksNotShownHere =
	`This page is not allowed to show links. Open it with the ${managedAccessText.shareCustody} permission to copy them.`;
/** Why the operator could not recover a room's manager link from here: the
 * detail of a refusal, so it carries no closing period, like its siblings. */
export const recoverManagerJoinFirst = "Join the room before recovering its manager link";
export const roomCapabilityWait = "Wait for the room link operation to finish.";
export const roomLinkNoneHint = "You don't hold this room's link. A room manager can create one and hand it to you.";
export const roomLinkHandedHint =
	"Someone handed you this room without its link, so you hold it only while this page stays open, and /invite hands it on the same way. A room manager can create a link that anyone can hold and keep.";
