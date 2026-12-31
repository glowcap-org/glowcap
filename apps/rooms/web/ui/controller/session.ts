// What an established Rooms session can do for this tab, split by the surface
// that asks: directory, conversation, room, workspace, and operations.

import type { ProfileKind } from "../../../lib/room/presence.ts";
import { invariant } from "../../../lib/invariant.ts";
import { createContext, useContext } from "react";
import type {
	OperatorCategory,
	OperatorFilter,
	OperatorResetScope,
	OperatorRetireBatch,
} from "../../../lib/operator_vocabulary.ts";
import type { OperatorInventoryScope } from "../ops/capabilities.ts";
import type { OperatorActivity } from "../session/operator_activity.ts";
import type { BridgeForm } from "../../../lib/bridge/form.ts";
import type { RoomAuthorityKind } from "../../../lib/room/authority.ts";
import type { LineAct } from "../../../lib/room/thread_line.ts";
import type { RoomPolicy } from "../rooms/room_policy.ts";
import type { DirId } from "../rooms/directory.ts";
import type { DmConv, ViewerDirection } from "../rooms/conversation.ts";
import type { OperationsCapability } from "../application_data.ts";
import type { DmMode } from "../server/dm_transport.ts";
import type { RoomDestination } from "../rooms/joining.ts";
import type { RefusedJoin } from "../rooms/admission_feedback.ts";
import type { RoomsError, RoomsErrorCode } from "../../../lib/error_codes.ts";

/** Why a deployment request failed. One left `unanswered` may have reached the
 * host all the same. */
export interface DeploymentFailure {
	readonly why: string;
	readonly unanswered: boolean;
}

/** How a directory is reached. */
interface ReachOptions {
	/** Make it the home directory. */
	home?: boolean;
	signal?: AbortSignal;
}

/** How a join ended. One with no `text` has nothing to say: it gave way to
 * something opened since, or the page asked for a server. */
export type JoinOutcome =
	| { readonly ok: true }
	| {
		readonly ok: false;
		readonly code: RoomsErrorCode | null;
		readonly text: string;
		readonly failure?: RoomsError;
	};

export type JoinNicknameIntent =
	| { readonly kind: "exact"; readonly name: string }
	| { readonly kind: "automatic"; readonly base: string };
/** The name an act goes by in a directory. With none, the directory keeps the
 * one it has for its reader, and a room is entered to watch it. */
export type JoinName = JoinNicknameIntent | { readonly kind: "none" };

interface RoomsDirectoryController {
	// Each verb below settles when its work does and never rejects; its
	// failure has already been told. A control awaits one to show it busy.
	/** This and the next settle to whether the room opened. */
	pickRoom(dir: DirId, name: string, key?: string): Promise<boolean>;
	openManagedRoom(dir: DirId, label: string, policy: RoomPolicy): Promise<boolean>;
	/** Take up an invitation. Answers the refusal, or the empty string. */
	acceptInvite(id: string): Promise<string>;
	/** Put an invitation away. Answers the refusal, or the empty string. */
	declineInvite(id: string): Promise<string>;
	leaveRoom(key: string): Promise<void>;
	leaveDirectory(dir: DirId): Promise<void>;
	/** Open a held conversation from a control that says its own refusal. */
	openConv(key: string): Promise<void>;
	/** Open a held conversation. Settles to whether the page shows it, which it
	 * can while the session refuses to keep the choice. */
	showConv(key: string): Promise<boolean>;
	closeDm(conv: DmConv): Promise<void>;
	/** Leave the open conversation. Answers the refusal, or the empty string. */
	endConv(): Promise<string>;
	releaseNick(dir: DirId): Promise<string>;
	/** Go by a name in a directory this session holds. Settles once the
	 * directory has registered it, to the refusal or the empty string. */
	takeName(dir: DirId, nick: JoinNicknameIntent, signal?: AbortSignal): Promise<string>;
	/** Mark one directory this session holds, or the one its server hosts, as
	 * its home directory, or none.
	 * Answers the refusal, or the empty string. */
	chooseHomeDirectory(dir: DirId | null): Promise<string>;
	dirAddress(dir: DirId): string;
	directoryId(locator: string): DirId | null;
	/** The room's final answer to a join. Expected protocol failures retain their
	 * code so the field that can repair one receives it. Unknown failures still
	 * carry reader-facing text through the same boundary. Every verb here that
	 * reaches through a Rooms server first asks the page for one when it has
	 * none, and then answers as nothing happened: the ask is the answer, and
	 * the act picks up after the reload a chosen server takes. */
	join(destination: RoomDestination, nick: JoinName, options?: ReachOptions): Promise<JoinOutcome>;
	/** Ask again for a refused join, exactly as it was asked. Settles to whether
	 * it landed, having said why when it was refused. */
	retryJoin(join: RefusedJoin): Promise<boolean>;
	/** Reach a directory without entering a room in it, so a card can offer its
	 * listing before asking which room. An empty address names this page's own.
	 * Answers the refusal, or the empty string when the directory is reached
	 * or the page is asking for a server. */
	reachDirectory(address: string, nick: JoinName, options?: ReachOptions): Promise<string>;
}

export interface RoomsConversationController {
	/** Settles to whether the conversation opened. A failure has already been told. */
	startDm(who: string): Promise<boolean>;
	/** Reconnect to the exact peer registration. An empty string is success,
	 * or the page asking for a server. */
	recoverDm(key: string): Promise<string>;
	/** Give up a reconnect on its way. */
	stopReconnect(key: string): void;
	retry(key: string, id: number): void;
	withdraw(key: string, id: number): void;
	mention(who: string, thread?: string, conversation?: string): void;
	/** The verbs below write the draft on screen, or with `thread` the
	 * draft of that room thread of it, whose lines post into the thread.
	 * `send` with `toAgent` sends a line to an agent in its session, as
	 * written, so a leading slash is the agent's command and not the room's. */
	setDraft(text: string, thread?: string): void;
	/** Write a command into the draft on screen for the reader to finish and
	 * send, setting aside what they had there. */
	startCommand(text: string): void;
	/** Put down the change or command the composer holds, and take up what it
	 * interrupted. */
	resumeDraft(thread?: string): void;
	useSessionDraft(key: string): void;
	recallLastSent(thread?: string): string | null;
	send(thread?: string, toAgent?: boolean): void;
	/** Post `act` as a line in conversation `key`, into the thread of the bot
	 * `poster` in a room. Settles once the line is posted, and rejects with
	 * the refusal. */
	act(key: string, act: LineAct, thread: string | null): Promise<void>;
	openFile(key: string, id: number): void;
	openViewer(key: string, id: number): void;
	stepViewer(direction: ViewerDirection): void;
	/** Send the typing level for the conversation under `key`, on screen or not. */
	setTyping(key: string, on: boolean): void;
	setStanding(standing: string): Promise<void>;
	setDirStanding(dir: DirId, standing: string | null): Promise<void>;
	setRoomProfile(key: string, kind: ProfileKind, about: string): Promise<void>;
	setRoomStanding(key: string, standing: string | null): Promise<void>;
}

export interface RoomsRoomController {
	/** The canonical member names accepted for future messages in this room. */
	setRoomAudience(key: string, names: readonly string[]): Promise<readonly string[]>;
	/** The declared bridge form for a room, or null when its bridge declares
	 * none. Asked when a reader opens the surface, because a form is declared
	 * for the state its bridge is in now. */
	bridgeForm(key: string): Promise<BridgeForm | null>;
	/** Submit one bridge form act for a room. The scope is the bridge's own
	 * word for how far the answers reach, the bridge judges the answers when
	 * they are replayed to it, and secrets never enter the workspace or the
	 * browser store. Resolves with "" once applied, or the refusal a reader
	 * can act on. */
	submitBridgeForm(
		key: string,
		scope: string,
		action: string,
		answers: Record<string, string>,
		secrets: Record<string, string>,
	): Promise<string>;
	/** Take or claim the room's moderator capability. Resolves with the refusal,
	 * or "" once held. */
	stewardRoom(key: string, link?: string): Promise<string>;
	managerRoom(key: string, link: string): Promise<string>;
	dropRoomManager(key: string, token: string): Promise<string>;
	revokeManagedRoomAuthority(key: string, kind: "room" | "steward", token: string): Promise<string>;
	unregisterManagedRoom(key: string): Promise<string>;
	setManagedRoomPolicy(key: string, policy: RoomPolicy): Promise<string>;
	/** Stop retaining this session's moderator authority without revoking other holders. */
	dropRoomModerator(key: string, token: string): Promise<string>;
	createRoomLink(key: string): Promise<string>;
	/** Explicitly recover a room whose exact authority retired. A public room
	 * retries by name. A held room supplies a current exact link. */
	recoverRoom(key: string, link?: string): Promise<string>;
	/** Stop taking part in a room and go on watching it. Answers the refusal, or
	 * the empty string. */
	watchRoom(key: string): Promise<string>;
	/** Ask a member out. Resolves with the refusal, or "" once asked. */
	askRoomMemberOut(key: string, name: string): Promise<string>;
}

export interface RoomsWorkspaceController {
	applySettings(next: { dm?: DmMode }): Promise<void>;
	exportRoomsState(includeCapabilities?: boolean): Promise<string>;
	importRoomsState(raw: string): Promise<string>;
	clearRoomsState(): Promise<string>;
	setKeepHistory(keep: boolean): Promise<void>;
	takeArchivePeer(sturdyref: string): Promise<string>;
	retryHistory(): Promise<string>;
	useOwnedArchive(): Promise<void>;
	shareArchiveHistory(key: string, peer?: string, records?: "line" | "standing"): Promise<string>;
	offerDurableArchive(key: string, peer?: string, records?: "line" | "standing"): Promise<string>;
	readArchiveShare(id: string): Promise<string>;
	dropArchiveShare(id: string): void;
	listIssuedArchiveShares(): Promise<readonly import("../../../lib/archive/handover.ts").ArchiveDurableShareView[]>;
	revokeIssuedArchiveShare(id: string): Promise<string>;
}

export interface RoomsOperationsController {
	readonly operatorActivity: OperatorActivity;
	watchOpsBundle(changed: () => void | Promise<void>): () => void;
	/** Open a bridge-gateway connection from the answers a reader filled into
	 * the gateway's own connection form. Answers the connection's id, or why
	 * the gateway refused. */
	openBridgeConnection(answers: Record<string, string>): Promise<string | { readonly id: string }>;
	closeBridgeConnection(connectionId: string): Promise<string>;
	/** Add a lease under a connection from the gateway's lease-form answers. */
	addBridgeLease(connectionId: string, answers: Record<string, string>): Promise<string>;
	removeBridgeLease(connectionId: string, leaseId: string): Promise<string>;
	readOpsBundle(): Promise<string>;
	replaceOpsBundle(pasted: string): Promise<{
		bundle: string;
		failures: readonly { capability: OperationsCapability | null; reason: string }[];
	}>;
	refreshOpsCap(cap: OperationsCapability): Promise<void>;
	listenerUp(transport: string, options?: Record<string, string | number>): Promise<string>;
	listenerDown(id: number): Promise<string>;
	giveRoomStewardship(name: string): Promise<string>;
	giveRoomManager(name: string): Promise<string>;
	/** Send the same guarded choice for one room as for several. */
	retireOperatorRoom(category: "rooms" | "stewardships", row: readonly string[]): Promise<string>;
	revokeRoomLink(name: string, version: string): Promise<string>;
	/** Retire one exact room, moderator, or manager link for every holder. */
	revokeRoomAuthority(kind: RoomAuthorityKind, token: string): Promise<string>;
	recoverRoomManager(key: string): Promise<string>;
	revokeNick(nick: string, sessionId: string): Promise<string>;
	disconnectSession(id: string): Promise<string>;
	releaseOperatorReference(id: string): Promise<string>;
	clearOperatorTrouble(): Promise<string>;
	resetOperatorScope(scope: OperatorResetScope): Promise<string>;
	deploymentSnapshot(): Promise<unknown>;
	/** Null once the directory has the request. */
	requestDeployment(input: string): Promise<DeploymentFailure | null>;
	/** Shows the next page of one list, or every page after it for as long as
	 * `onward` says to go on. */
	loadMoreOperator(category: OperatorCategory, onward?: () => boolean): Promise<string>;
	/** Keeps the operator lists as their directory has them until the answer
	 * is called. The pane that draws them holds this while it is up. */
	followOperator(): () => void;
	/** Read every inventory again through a search and a filter. Whichever is
	 * left out stays as it was last asked for. */
	searchOperator(selection: string, search?: string, filter?: OperatorFilter): Promise<string>;
	/** Dispatch a row action only for the selection that drew that row. */
	runOperatorInventoryAction(selection: string, request: () => Promise<string>): Promise<string>;
	/** What a run over many operator rows acts through. */
	operatorReach: OperatorReach;
	publishPeeredRoom(key: string, name: string): Promise<string>;
	revokePeeredPublication(id: string): Promise<string>;
}

/** The directory takes either exact rows or a bounded pass over a filter. */
export type OperatorBatch =
	| { category: Exclude<OperatorCategory, "trouble">; rows: readonly (readonly string[])[] }
	| { category: OperatorCategory; search: string; limit: number; filter: OperatorFilter };

/** The operator link as a run over its rows needs it. */
export interface OperatorReach {
	/** The way to the operator link held now, whatever is held later. */
	hold(): (batch: OperatorBatch) => Promise<OperatorRetireBatch>;
	selection(): string | null;
	/** The one read after a run, while it still holds the lists. */
	refresh(inventory: OperatorInventoryScope): Promise<void>;
}

/** UI-facing commands owned by the established local or attached session. */
export interface RoomsSessionController
	extends
		RoomsDirectoryController,
		RoomsConversationController,
		RoomsRoomController,
		RoomsWorkspaceController,
		RoomsOperationsController {}

export const RoomsSessionContext = createContext<RoomsSessionController | null>(null);

export const RoomsSessionProvider = RoomsSessionContext.Provider;

export function useRoomsSession(): RoomsSessionController {
	const controller = useContext(RoomsSessionContext);
	if (controller == null) {
		invariant(false, "rooms: session behavior was requested before a session was established");
	}
	return controller;
}
