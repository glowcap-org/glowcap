// What the page says of an access and its changes before any access card has
// loaded. The cards' own copy is in `managed_access.ts`.
import type { RoomsErrorCode } from "../error_codes.ts";
import type { FailureWords } from "./failure.ts";
import { sessionTryNow } from "./page.ts";

export const accessAnswers = {
	"presentation": "Session presentation",
	"observation": "Session observation",
	"management": "Session management",
	"activity": "Session activity",
	"committedEdit": "Saved.",
	"sentUnreached":
		`Your change was sent, but this access can’t be reached to confirm it. ${sessionTryNow} checks it.`,
	"unsentEdit": "Your change wasn’t sent. Discard it to make another.",
	"removeHere": "Remove it from your list.",
	"removeInManage": "Choose Manage to forget it.",
	"conflictIssue":
		"Your access changed while this was being created, so nothing was created. Review it and try again.",
	"issueBusy": "Wait for the access to finish being created.",
	"missingEdit": "Rooms couldn’t confirm whether your change was saved. It is kept, so you can check again.",
	"missingIssue":
		"Rooms couldn’t confirm whether the access was created. Your request is kept, so you can check again.",
	"staleEdit":
		"Someone else changed this access while you were editing, so your change wasn’t saved. It is kept here.",
	"prepareControl": "Create management link",
	"recoverReturned": "Finish setting it up",
	"shareCustody": "Share keys and links",
} as const;
export const savedControlSource = (id: string): string => `Saved management control ${id}`;
/** An access row whose access the page's link could not reach. The failure's
 * own words are about a session link, and the row's subject is the access.
 * Each action holds whatever the row offers. A row whose Try now cannot help
 * names its Remove after these words, where its offers put it. */
export const unreachedAccess: ReadonlyMap<RoomsErrorCode, FailureWords> = new Map([
	["session-unreachable", {
		summary: "Rooms couldn’t reach this access’s session.",
		action: "Try again once the device or server keeping it is running.",
	}],
	["session-request-timed-out", {
		summary: "This access’s session didn’t answer in time.",
		action: "Try again in a moment.",
	}],
	["session-not-reached-yet", {
		summary: "Rooms ran out of time before it could reach this access’s session.",
		action: "Try again in a moment.",
	}],
	["session-restoration-failed", {
		summary: "Rooms couldn’t restore this access from what this browser saved.",
		action: "Try again once its session is running.",
	}],
	// Its session waits for a transport this browser can use, which nothing
	// done from this browser brings, so trying again here cannot help.
	["saved-transport-unavailable", {
		summary: "This browser can’t reach the kind of address this access’s session uses.",
		action: "Open it from a browser or device that can.",
		retry: "after-request-change",
	}],
	["session-capability-gone", {
		summary: "This access no longer works, because its session no longer holds it.",
		action: null,
	}],
]);
