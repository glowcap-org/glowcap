// What each command conflicts with at the shared command boundary. Equal text is
// never an identity for a new post. Mutation conflicts name the exact target.
import { SESSION_COMMAND_REQUIREMENTS } from "../../../../lib/generated/session_content_data.ts";

type CommandName = keyof typeof SESSION_COMMAND_REQUIREMENTS;
type Conflict =
	| "workspace"
	| "directory"
	| "conversation"
	| "line"
	| "distinct"
	| "setting"
	| "peer"
	| "newRoom"
	| "archive"
	| "operator";

export const GESTURES = {
	clearWorkspace: "workspace",
	setDraft: "distinct",
	select: "distinct",
	acceptInvitation: "conversation",
	dismissInvitation: "conversation",
	receiveRoomLinkInvitation: "conversation",
	setStanding: "setting",
	joinDirectory: "directory",
	leaveDirectory: "directory",
	setDirectoryNick: "directory",
	chooseDirectoryNickname: "directory",
	joinRoom: "conversation",
	startDirect: "peer",
	openDirect: "conversation",
	publishPeeredRoom: "conversation",
	revokePeeredRoom: "conversation",
	replaceOperationsCapabilities: "workspace",
	replaceOperationsBundle: "workspace",
	leaveConversation: "conversation",
	closeDirect: "conversation",
	setDirectoryStanding: "directory",
	setRoomProfile: "conversation",
	declareBot: "conversation",
	setRoomStanding: "conversation",
	setRoomAudience: "conversation",
	setEffectiveStanding: "conversation",
	dropRoomModerator: "conversation",
	dropRoomManager: "conversation",
	submitRoomBridgeForm: "conversation",
	setIgnoredNames: "setting",
	setIgnoredName: "setting",
	chooseHistoryRetention: "setting",
	chooseConnection: "setting",
	chooseHomeDirectory: "setting",
	selectArchive: "setting",
	takeRoomLink: "conversation",
	ensureRoomLink: "conversation",
	linkRoom: "conversation",
	takeRoomModerator: "conversation",
	takeRoomManager: "conversation",
	recoverRoomManager: "conversation",
	openManagedRoom: "newRoom",
	enterRoom: "conversation",
	offerRoom: "conversation",
	shareArchiveHistory: "conversation",
	offerDurableArchive: "conversation",
	revokeIssuedArchiveShare: "archive",
	applyRoomProfile: "conversation",
	setRoomSubject: "conversation",
	setRoomAway: "conversation",
	retireRoomMembership: "conversation",
	kickRoomMember: "conversation",
	issueRoomModerator: "conversation",
	say: "distinct",
	directReady: "conversation",
	offerDirectInbox: "conversation",
	editLine: "line",
	withdrawLine: "line",
	operator: "operator",
	revokeManagedRoomAuthority: "conversation",
	unregisterManagedRoom: "conversation",
	setManagedRoomPolicy: "conversation",
	operations: "distinct",
} satisfies Record<CommandName, Conflict>;

export function gestureScope(name: string, args: readonly string[]): string | null {
	const conflict: Conflict | undefined = GESTURES[name as CommandName];
	if (conflict == null || conflict === "distinct") return null;
	if (conflict === "setting") {
		return JSON.stringify(["setting", name === "setIgnoredName" ? "setIgnoredNames" : name]);
	}
	const count = conflict === "workspace" ? 0 : ["line", "peer", "newRoom"].includes(conflict) ? 2 : 1;
	return JSON.stringify([conflict, ...args.slice(0, count)]);
}

/** Parent retirement conflicts with work using its authority. Independent
 * line mutations and rooms otherwise proceed. Selection and draft are local
 * intentions, so the admission fence decides their current row, not a mutex. */
export function gesturesConflict(
	a: { name: string; args: readonly string[]; scope: string | null },
	b: { name: string; args: readonly string[]; scope: string | null },
	directoryOf: (conversation: string) => string | undefined,
): boolean {
	if (a.scope != null && a.scope === b.scope) return true;
	if ([a.name, b.name].includes("clearWorkspace")) return true;
	for (const [retirement, work] of [[a, b], [b, a]]) {
		if (work.name === "select" || work.name === "setDraft") continue;
		if (retirement.name === "leaveConversation" && retirement.args[0] === work.args[0]) return true;
		if (
			retirement.name === "leaveDirectory" &&
			(retirement.args[0] === work.args[0] || retirement.args[0] === directoryOf(work.args[0]))
		) return true;
	}
	return false;
}
