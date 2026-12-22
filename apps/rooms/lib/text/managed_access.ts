// Copy for explicit session use and separately held management.
import type { FailureWords } from "./failure.ts";
import type { RoomsErrorCode } from "../error_codes.ts";
import { sessionTryNow } from "./page.ts";
import { accessLabelFits } from "../limits.ts";
export const managedAccessText = {
	"title": "Session access",
	"heldTitle": "Access",
	"held": "Unnamed access",
	"revokedName": "Revoked access",
	"ownControl": "This session",
	"ownSaid": "Your own access",
	"ownEditLead":
		"Your own access to this session. Everything you share comes from it, so it can't be paused or revoked.",
	"advancedSaid": "Onward sharing and future changes",
	"sharingLead":
		"Give a person or device its own link to this session, allowing only what you choose. Pause or revoke it any time.",
	"issuancePolicy": "Pause, revoke or rename it later from its card.",
	"noControl": "Nothing to manage. A session link someone gave you lets you use it, not manage it.",
	"editLead": "Change what this access allows, pause it, or revoke it.",
	"endedLead": "This access was revoked. It no longer works, and nothing about it can change.",
	"ancestor": "An access it was created under is paused or revoked, which limits this one too.",
	"savePermissions": "Save permissions",
	"label": "Name",
	"saveLabel": "Save name",
	"revokeAsk": "Revoke…",
	"revokeConfirm": "Revoke this access?",
	"revokeSaid":
		"Anyone using its link loses access at once, and so does any access created from it. This can't be undone. It leaves your list, and stays on record as revoked under the access it came from.",
	"keep": "Keep it",
	"revoke": "Revoke",
	"reapply": "Save mine instead",
	"discard": "Discard mine",
	"missingEdit": "Rooms couldn't confirm whether your change was saved. It is kept, so you can check again.",
	"recoverEdit": "Check again",
	"unsentEdit": "Your change wasn't sent. Discard it to make another.",
	"sentUnreached":
		`Your change was sent, but this access can't be reached to confirm it. ${sessionTryNow} checks it.`,
	"committedEdit": "Saved.",
	"staleEdit":
		"Someone else changed this access while you were editing, so your change wasn't saved. It is kept here.",
	"shareControlSaid":
		"Create a link that lets someone else manage this access. They can do only what you choose here, and you keep your own control.",
	"prepareControl": "Create management link",
	"shareEdit": "Change its permissions",
	"shareEditSaid": "Up to the limit your own access has.",
	"uninspectable": "This link can't see the access it manages, so its permissions aren't shown.",
	"powerless":
		"This access was created without any way to manage it, so it can't be changed, paused or revoked from here.",
	"copyControl": "Copy management link",
	"giveUpControl": "Give it up",
	"observeWorkspace": "See the session",
	"interactWorkspace": "Act in the session",
	"replaceWorkspace": "Replace the session's rooms and settings",
	"manageCustody": "Add or remove keys and links",
	"shareCustody": "Share keys and links",
	"resolvePending": "Finish interrupted changes",
	"useOperations": "Use the Operations pages",
	"history": "Read message history",
	"readArchive": "Read the saved archive",
	"readFile": "Open files",
	"custom": "Custom",
	"customSaid": "Choose each permission yourself.",
	"reading": "Also allow",
	"saveControl": "Save",
	"controlLink": "Management link",
	"holdControl": "Add",
	"controlLinkHint": "Ask the person sharing access to choose Manage, then Create management link.",
	"holdRow": "A management link someone gave you",
	"holdAsk": "Add…",
	"holdTitle": "Add a management link",
	"holdLead":
		"Paste a management link here to see or change someone’s access. Your permissions depend on what they shared.",
	"issueAsk": "New access…",
	"issuePendingAsk": "Resume new access…",
	"issueTitle": "New access",
	"noDelegation":
		"Your access can't pass management on, so this new access can't be paused, changed or revoked once it exists.",
	"activeLabel": "Active",
	"statusLabel": "Status",
	"activeSaid": "Works now. Turn it off to pause it.",
	"pausedNowSaid": "Paused. It stays idle until you turn it back on.",
	"revokeRow": "Revoke",
	"revokeRowSaid": "Ends this access for good, along with any access created from it.",
	"removeRow": "Remove from your list",
	"forgetManagement": "Forget management",
	"forget": "Forget",
	"removeRowSaid": "The access stays active or paused. To end it, revoke it first.",
	"removeAsk": "Forget…",
	"remove": "Remove",
	"removeConfirm": "Give up management of this access?",
	"removeSaid":
		"Anyone using this access keeps it. To manage it here again, you’ll need a management link for this entry. The access it came from can’t restore it.",
	"removeUnconfirmedSaid":
		"Your last change to it was sent, but no answer came back. Removing it stops Rooms checking whether that change was made, and doesn't undo it.",
	"endedSaid": "It no longer works. Removing it only tidies your list.",
	"descendantsTitle": "Created from this access",
	"loadingDescendants": "Reading…",
	"labelTooLong": "That label is too long.",
	"labelMalformed": "That label has text Rooms can't save.",
	"labelPlaceholder": "Who or what it's for, like Sam's laptop",
	"issueActiveSaid": "Works as soon as it is created. Turn it off to create it paused.",
	"issuePausedSaid": "Created paused. Turn it on from its card when you're ready.",
	"depth": "Onward sharing",
	"depthRefused": "Onward sharing needs a whole number. Enter 0 to keep the access with its holder.",
	"depthSaid": "How many times its holder can pass it on. 0 keeps it with them.",
	"powers": "Advanced",
	"powersShare": "They can",
	"pausePower": "Pause",
	"resumePower": "Resume",
	"revokePower": "Revoke",
	"inspect": "See its details",
	"delegateControl": "Pass management on",
	"delegateControlSaid": "They can create narrower management links of their own.",
	"editPolicy": "Changing its permissions later",
	"editNoneSaid": "Its permissions stay as set.",
	"issueAccess": "Creating access from it",
	"issueNoneSaid": "No access can be created from it.",
	"ceilingNone": "Not allowed",
	"ceilingWithin": "Within these permissions",
	"ceilingWithinSaid": "You can remove and restore what's set above.",
	"ceilingAll": "Up to what you can grant",
	"ceilingAllSaid": "You can widen it later, as far as your own access allows.",
	"ceilingCustomSaid": "Choose the most it could ever allow.",
	"create": "Create access",
	"missingIssue":
		"Rooms couldn't confirm whether the access was created. Your request is kept, so you can check again.",
	"recoverIssue": "Check again",
	"conflictIssue":
		"Your access changed while this was being created, so nothing was created. Review it and try again.",
	"reviewIssuer": "Review and try again",
	"committedIssue": "Access created.",
	"manageIssued": "To manage this access, choose Manage beside its name in Session access.",
	"copyAccessOnce": "Copy the link now. It’s shown only once. To use it, paste it in the Session link field.",
	"copyAccess": "Copy access link",
	"recoverReturned": "Finish setting it up",
	"issueLinkPending": "Its link isn't made yet, so nobody can use it. Finish setting it up to get the link.",
	"issueBusy": "Wait for the access to finish being created.",
	"removeHere": "Remove it from your list.",
	"removeInManage": "Choose Manage to forget it.",
	"issueAnswerPending": "Waiting for the session to answer. You can close this, and the share goes on.",
	"issueSourceUnreached":
		`Rooms can't reach the access you're sharing from right now. Choose ${sessionTryNow} on it in the list of access, and this share goes on from there.`,
	"issueSourceGone":
		"Rooms can't reach the access you're sharing from, so nothing can be shared from it. Share from another access.",
	"descriptive":
		"To change an entry, choose Manage beside it in Session access. If it’s missing there, add its management link.",
	"unlabelled": "Unnamed access",
	"notSaved": "Not saved",
	"permissionsTitle": "Permissions",
	"shareTitle": "Let someone else manage it",
	"more": "Show more",
	"presentation": "Session presentation",
	"observation": "Session observation",
	"management": "Session management",
	"activity": "Session activity",
	"manage": "Manage…",
	"done": "Done",
} as const;
/** A narrower control whose answer was lost, which the next press asks for
 * again with the same choices. */
export const narrowerPending =
	`Rooms couldn't confirm the management link you asked for last, so its choices stay. ${managedAccessText.prepareControl} asks the session for that same link. ${managedAccessText.giveUpControl} lets you choose again. If that link was made, it was never shown, so no one has it.`;
export const issueLead = (label: string): string =>
	`You’re sharing from “${label}”. Choose which permissions to pass on.`;
/** A row's short account of its access: the picker's names, side by side. */
export const permissionLine = (names: readonly string[]): string =>
	names.length === 0 ? "Allows nothing." : names.join(" · ");
export const allowedPermissions = (names: readonly string[]): string =>
	names.length === 0
		? "Allows nothing."
		: `Allows ${names.length === 1 ? names[0] : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`}.`;
export const savedControlSource = (id: string): string => `Saved management control ${id}`;
/** An access row whose access the page's link could not reach. The failure's
 * own words are about a session link, and the row's subject is the access.
 * Each action holds whatever the row offers. A row whose Try now cannot help
 * names its Remove after these words, where its offers put it. */
export const unreachedAccess: ReadonlyMap<RoomsErrorCode, FailureWords> = new Map([
	["session-unreachable", {
		summary: "Rooms couldn't reach this access's session.",
		action: "Try again once the device or server keeping it is running.",
	}],
	["session-request-timed-out", {
		summary: "This access's session didn't answer in time.",
		action: "Try again in a moment.",
	}],
	["session-not-reached-yet", {
		summary: "Rooms ran out of time before it could reach this access's session.",
		action: "Try again in a moment.",
	}],
	["session-restoration-failed", {
		summary: "Rooms couldn't restore this access from what this browser saved.",
		action: "Try again once its session is running.",
	}],
	// Its session waits for a transport this browser can use, which nothing
	// done from this browser brings, so trying again here cannot help.
	["saved-transport-unavailable", {
		summary: "This browser can't reach the kind of address this access's session uses.",
		action: "Open it from a browser or device that can.",
		retry: "after-request-change",
	}],
	["session-capability-gone", {
		summary: "This access no longer works, because its session no longer holds it.",
		action: null,
	}],
]);
export const permissionDependency = (permission: string, prerequisite: string): string =>
	`${permission} requires ${prerequisite}.`;
export const permissionMatch = (label: string): string => `Matches ${label}.`;
export const unavailablePermissions = (permissions: readonly string[]): string =>
	`Unavailable: ${permissions.join(", ")}`;
export const statusTag: Record<"active" | "paused" | "revoked" | "uninspected", string> = {
	active: "Active",
	paused: "Paused",
	revoked: "Revoked",
	uninspected: "Uninspected",
};
export const currentPermissions = (permissions: readonly string[]): string =>
	`Current permissions: ${permissions.join(", ") || "none"}.`;
export const currentLabel = (label: string): string => `Current name: ${label || managedAccessText.unlabelled}.`;

/** What a field says of an access label the session would refuse, or nothing. */
export const accessLabelSaid = (label: string): string =>
	accessLabelFits(label)
		? ""
		: label.isWellFormed()
		? managedAccessText.labelTooLong
		: managedAccessText.labelMalformed;
