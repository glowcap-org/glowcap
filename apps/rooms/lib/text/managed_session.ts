// Copy for managed workspace operation, recovery and access notices.
import { historyReadAgain, historyTitle, sessionChangesName, sessionSettingsLocation } from "./session_places.ts";

export const managedSessionText = {
	browserPreferences: "Browser preferences",
	capabilityExport: "Link export",
	followParentChanged: "The parent view changed. Open this item again from that view.",
	followUnreadable: "This page cannot read the live update its session sent.",
	directRoute: "Direct message path",
	directSession: "Direct message session",
	workspaceHistory: "Session history",
	workspaceConflict: "The session changed. Check what is selected, then do it again.",
	acquisitionConflict: "The session changed before access was saved. Check what is selected, then try again.",
	acquisitionRefused: "The session refused this change, so nothing was saved.",
	acquisitionUnknown:
		`Rooms couldn’t tell whether this change was saved. Pick it back up from ${sessionChangesName}.`,
	composerBusy: "Two sends are still in progress. Keep this draft and send it when they finish.",
	archiveOfferMissing: "The original archive offer is no longer held",
	archiveUnavailable:
		`The selected archive peer is unavailable. Messages still reach their recipients. When it returns, choose ${historyReadAgain} under ${historyTitle} in ${sessionSettingsLocation}.`,
	archiveReadPermission: "This access doesn’t allow reading the selected archive.",
	receivingConversationMissing: "The receiving conversation is no longer open",
	operationsInventory: "Operations inventory",
	operationsAcquisitionRefused: "Rooms couldn’t get the Operations links.",
	resultRecovery: "Original result recovery",
	leaveUnfinished: "Rooms couldn’t confirm the departure. If the conversation is still open, leave it from its menu",
	followUpFailed: "A change went through, but a step after it did not finish",
	changeUnread: "A change went through, but Rooms couldn’t read the session afterward",
	joiningDirectory: "Joining a directory",
	joiningListedRoom: "Joining a listed room",
	changingSession: "Changing the session",
	importingSession: "Importing rooms and settings",
	receivingDirect: "Receiving a direct message",
	openingRoomLink: "Opening a room link",
	resultAcquisition: "The change went through, but its result still needs recovery.",
	membershipEnded: "Membership ended",
	sharedRoom: "Shared room",
	workspaceShutdown: "Session shutdown",
	roomsConnection: "Rooms connection",
	sessionReconnect: "Reconnecting to the session",
	roomsServer: "Rooms server",
	directoryUnavailable:
		"Rooms couldn’t reach this directory with the saved access. Review its connection or access before retrying.",
	workspaceAccess: "Session access",
	revoked: "This session access has been revoked.",
	receiptRetired: "This change already finished.",
	resultExpired: "This change went through, but what it returned is no longer available.",
	outOfScope: "This access doesn’t cover the selected session.",
} as const;
export const sharedHistoryLabel = (conversation: string): string => `History of ${conversation}`;
export const openingDirect = (peer: string): string => `Opening a direct message with ${peer}…`;
