// Copy for the access cards, which load with Settings. What the page says before
// they load is in `access_answers.ts`.
import { accessAnswers } from "./access_answers.ts";
import { sessionTryNow } from "./page.ts";
import { MAX_SHARING_DEPTH } from "../generated/application_data.ts";
import { accessLabelFits } from "../limits.ts";
export const accessText = {
	...accessAnswers,
	"title": "Session access",
	"heldTitle": "Access",
	"held": "Unnamed access",
	"revokedName": "Revoked access",
	"ownControl": "This session",
	"ownSaid": "Your own access",
	"ownEditLead":
		"Your own access to this session. Everything you share comes from it, so it can’t be paused or revoked.",
	"advancedSaid": "Sharing it further and changing it later",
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
		"Anyone using its link loses access at once, and so does any access created from it. This can’t be undone. It leaves your list, and stays on record as revoked under the access it came from.",
	"keep": "Keep it",
	"revoke": "Revoke",
	"reapply": "Save mine instead",
	"discard": "Discard mine",
	"recoverEdit": "Check again",
	"shareControlSaid":
		"Create a link that lets someone else manage this access. They can do only what you choose here, and you keep your own control.",
	"shareEdit": "Change its permissions",
	"shareEditSaid": "Up to the limit your own access has.",
	"uninspectable": "This link can’t see the access it manages, so its permissions aren’t shown.",
	"powerless":
		"This access was created without any way to manage it, so it can’t be changed, paused or revoked from here.",
	"copyControl": "Copy management link",
	"giveUpControl": "Give it up",
	"observeWorkspace": "See the session",
	"interactWorkspace": "Act in the session",
	"replaceWorkspace": "Replace the session’s rooms and settings",
	"manageCustody": "Add or remove keys and links",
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
		"Your access can’t pass management on, so this new access can’t be paused, changed or revoked once it exists.",
	"activeLabel": "Active",
	"statusLabel": "Status",
	"activeSaid": "Works now. Turn it off to pause it.",
	"pausedNowSaid": "Paused. It stays idle until you turn it back on.",
	"thisAccess": "This access",
	"revokeRowSaid": "Ends this access for good, along with any access created from it.",
	"yourManagement": "Your management",
	"forget": "Forget",
	"removeRowSaid": "The access stays active or paused. To end it, revoke it first.",
	"removeAsk": "Forget…",
	"remove": "Remove",
	"removeConfirm": "Give up management of this access?",
	"removeSaid":
		"Anyone using this access keeps it. To manage it here again, you’ll need a management link for this entry. The access it came from can’t restore it.",
	"removeUnconfirmedSaid":
		"Your last change to it was sent, but no answer came back. Removing it stops Rooms checking whether that change was made, and doesn’t undo it.",
	"endedSaid": "It no longer works. Removing it only tidies your list.",
	"descendantsTitle": "Created from this access",
	"loadingDescendants": "Reading…",
	"labelTooLong": "That label is too long.",
	"labelMalformed": "That label has text Rooms can’t save.",
	"labelPlaceholder": "Like Sam’s laptop",
	"issueActiveSaid": "Works as soon as it is created. Turn it off to create it paused.",
	"issuePausedSaid": "Created paused. Turn it on from its card when you’re ready.",
	"depth": "Sharing it further",
	"powers": "Advanced",
	"powersShare": "They can",
	"pausePower": "Pause",
	"resumePower": "Resume",
	"revokePower": "Revoke",
	"inspect": "See its details",
	"delegateControl": "Pass management on",
	"delegateControlSaid": "They can create narrower management links of their own.",
	"editPolicy": "Changing its permissions later",
	"issueAccess": "Creating access from its card",
	"ceilingNone": "Not allowed",
	"ceilingWithin": "Within these permissions",
	"ceilingAll": "Up to what you can grant",
	"create": "Create access",
	"recoverIssue": "Check again",
	"reviewIssuer": "Review and try again",
	"committedIssue": "Access created.",
	"manageIssued": "To manage this access, choose Manage beside its name in Session access.",
	"copyAccessOnce": "Copy the link now. It’s shown only once. To use it, paste it in the Session link field.",
	"copyAccess": "Copy access link",
	"issuedHere":
		"The link opens this browser’s copy, so it works while this workspace is open here. Reloading keeps it working.",
	"issueLinkPending": "Its link isn’t made yet, so nobody can use it. Finish setting it up to get the link.",
	"issueAnswerPending": "Waiting for the session to answer. You can close this, and the share goes on.",
	"issueSourceUnreached":
		`Rooms can’t reach the access you’re sharing from right now. Choose ${sessionTryNow} on it in the list of access, and this share goes on from there.`,
	"issueSourceGone":
		"Rooms can’t reach the access you’re sharing from, so nothing can be shared from it. Share from another access.",
	"descriptive":
		"To change an entry, choose Manage beside it in Session access. If it’s missing there, add its management link.",
	"unlabelled": "Unnamed access",
	"notSaved": "Not saved",
	"permissionsTitle": "Permissions",
	"shareTitle": "Let someone else manage it",
	"more": "Show more",
	"manage": "Manage…",
	"done": "Done",
} as const;
/** A narrower control whose answer was lost, which the next press asks for
 * again with the same choices. */
export const narrowerPending =
	`Rooms couldn’t confirm the management link you asked for last, so its choices stay. ${accessText.prepareControl} asks for that same link, and ${accessText.giveUpControl} lets you choose again. If it was made, no one has seen it.`;
export const issueLead = (label: string): string =>
	`You’re sharing from “${label}”. Choose which permissions to pass on.`;
/** The answers to how far whoever holds an access can share it. */
export const sharingWords = {
	none: [accessText.ceilingNone, "Whoever has the link can use it, but can’t create access for others."],
	count: ["Limited", "At 1, they can create access for others. At 2, those people can too."],
	unlimited: ["Unlimited", "Everyone they share with can share too. Nobody gets more than this access allows."],
	box: "Levels",
	fewer: "One level fewer",
	more: "One level more",
	refused: `Enter a whole number from 1 to ${MAX_SHARING_DEPTH}.`,
} as const;
/** What each answer to changing an access later allows its manager. */
export const editWords = {
	none: "Its permissions stay as set.",
	within: "You can remove and restore what’s set above.",
	all: "You can widen it later, as far as your own access allows.",
	custom: "Choose the most it could ever allow.",
} as const;
/** What each answer to creating access from its card allows its manager. */
export const issueWords = {
	none: "You can’t create access from it yourself.",
	within: "You can create access with what’s set above.",
	all: "You can create access with anything you can grant.",
	custom: "Choose the most that access could ever allow.",
} as const;
/** A row's short account of its access: the picker's names, side by side. */
export const permissionLine = (names: readonly string[]): string =>
	names.length === 0 ? "Allows nothing." : names.join(" · ");
export const allowedPermissions = (names: readonly string[]): string =>
	names.length === 0
		? "Allows nothing."
		: `Allows ${names.length === 1 ? names[0] : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`}.`;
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
export const currentLabel = (label: string): string => `Current name: ${label || accessText.unlabelled}.`;

/** What a field says of an access label the session would refuse, or nothing. */
export const accessLabelSaid = (label: string): string =>
	accessLabelFits(label) ? "" : label.isWellFormed() ? accessText.labelTooLong : accessText.labelMalformed;
