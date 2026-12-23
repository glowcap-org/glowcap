// What this conversation is, wherever it is being asked.
//
// The directory card answers for the place this room or line lives on. This
// answers for the conversation itself: what kind of thing it is, how this tab
// reaches it, and the facts a reader would open the title to check. The
// directory's name is the door to that directory's conversation. A room shows
// its held room link below the facts, and a directory shows its address.
// Durable authority for either kind remains visible in the separate
// Capabilities tab.

import { useLeavePage } from "../commitment.tsx";
import { TextLine } from "../TextLine.tsx";
import { type Conv, conversationCarries, conversationTakesFiles, membersHere } from "../conversation.ts";
import type { DirView } from "../directory.ts";
import { useConversationMembers, useDirectRoute, useRoomBearer } from "../hooks.ts";
import { conversationReach, dirConnection, dmPath } from "../text.ts";
import { roomLinkTitle } from "../../../lib/text/room_authority.ts";
import {
	directoryConnection,
	factBridgedVia,
	factCarries,
	factCarriesSaid,
	factCopyAddressFor,
	factCopyRoomLink,
	factDirectMessage,
	factDirectory,
	factDirectoryAddress,
	factIrcChannel,
	factLine,
	factLineClosed,
	factLineLimit,
	factLineNotOpen,
	factLineOpen,
	factMembersHere,
	factModeratedRoom,
	factPath,
	factPeopleHere,
	factPrivateRoom,
	factPublicRoom,
	factSubject,
	factSubjectLink,
	factSubjectNone,
	factThisIs,
	factUpToBytes,
	factYourName,
} from "../../../lib/text/conversation.ts";
import { grantedNameSaid } from "./DirectoryFacts.tsx";
import { CopyField } from "../Copy.tsx";
import { subjectCopyLink } from "../../../lib/text/controls.ts";
import { Button } from "../Button.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { roomPreset } from "../room_policy.ts";
import type { RoomPolicy } from "../../../lib/room/policy.ts";

function roomKind(held: boolean, policy: RoomPolicy): string {
	if (held) return factPrivateRoom;
	return roomPreset(policy) === "moderated" ? factModeratedRoom : factPublicRoom;
}

function lineSaid(line: "introducing" | "live" | "closed"): string {
	if (line === "live") return factLineOpen;
	if (line === "closed") return factLineClosed;
	return factLineNotOpen;
}

export function ConvFacts(
	{ conv, dir, directory, bridgeOrigin = null }: {
		conv: Conv;
		dir: DirView | null;
		directory: string;
		bridgeOrigin?: string | null;
	},
) {
	const browser = useRoomsBrowser();
	const leavePage = useLeavePage("everything");
	const rooms = useRoomsSession();
	const roster = useConversationMembers(conv.type === "room" ? conv.key : null);
	const phase = dir?.session;
	const connection = dir == null ? null : dirConnection(dir.session, dir.statusText);
	const here = conv.type === "room" ? membersHere(roster) : 0;
	const asksLink = conv.type === "room" && conv.held;
	const bearer = useRoomBearer(asksLink ? conv : null, "link");
	// An open line's path is read from its live session when the card opens,
	// and the row waits for the answer rather than showing the saved choice.
	const route = useDirectRoute(conv.type === "dm" && conv.line === "live" ? conv : null);
	// A held room draws its address once the link read answers, rather than the
	// directory's address first and the room link a moment later.
	const reading = asksLink && bearer === undefined;
	const roomLink = bearer ?? undefined;
	const shared = roomLink ?? (dir === null ? null : rooms.dirAddress(dir.id));
	const addressKind = roomLink === undefined ? factDirectoryAddress : roomLinkTitle;
	const addressLabel = roomLink === undefined ? factCopyAddressFor(directory) : factCopyRoomLink;
	return (
		<div className="group well" data-arrival="fade">
			<dl className="dirfacts">
				<dt>{factThisIs}</dt>
				<dd>
					{conv.type === "room"
						? roomKind(conv.held, conv.policy)
						: conv.type === "dm"
						? factDirectMessage
						: factDirectory}
				</dd>
				<dt>{factDirectory}</dt>
				<dd>
					{dir === null ? directory : (
						<Button
							id="convcardDir"
							variant="link"
							onClick={() => leavePage(() => browser.showDirectory(dir.id))}
						>
							{directory}
						</Button>
					)}
				</dd>
				{connection !== null && (
					<>
						<dt>{directoryConnection}</dt>
						<dd>
							<span className={"dot " + phase} aria-hidden="true" />
							{connection.said}
							{connection.why !== "" && <span className="dirfact-why">{connection.why}</span>}
						</dd>
					</>
				)}
				<dt>{factYourName}</dt>
				<dd>{grantedNameSaid(dir)}</dd>
				{conv.type === "room" && (
					<>
						{bridgeOrigin !== null && (
							<>
								<dt>{factIrcChannel}</dt>
								<dd>{factBridgedVia(bridgeOrigin)}</dd>
							</>
						)}
						<dt>{factSubject}</dt>
						<dd>{conv.subject?.description ?? factSubjectNone}</dd>
						{conv.subject?.link !== undefined && (
							<>
								<dt>{factSubjectLink}</dt>
								<dd>
									<CopyField
										id="convcardSubjectLink"
										text={conv.subject.link}
										label={subjectCopyLink}
									/>
								</dd>
							</>
						)}
						<dt>{factMembersHere}</dt>
						<dd>{factPeopleHere(here)}</dd>
						{conv.lineBytes !== undefined && (
							<>
								<dt>{factLineLimit}</dt>
								<dd>{factUpToBytes(conv.lineBytes)}</dd>
							</>
						)}
						{
							/* Said only when something a message ordinarily carries is
						    missing here, for a seated participant: an ordinary room says
						    nothing, and an observer's seat already says what it cannot do. */
						}
						{conv.membership === "joined" && conv.membershipKind === "participant" &&
							(!conversationTakesFiles(conv) || !conversationCarries(conv, "previews") ||
								!conversationCarries(conv, "typing")) &&
							(
								<>
									<dt>{factCarries}</dt>
									<dd>
										{factCarriesSaid(
											conversationTakesFiles(conv),
											conversationCarries(conv, "previews"),
											conversationCarries(conv, "typing"),
										)}
									</dd>
								</>
							)}
					</>
				)}
				{conv.type === "dm" && (
					<>
						<dt>{factLine}</dt>
						<dd>{lineSaid(conv.line)}</dd>
						{route != null && (
							<>
								<dt>{factPath}</dt>
								<dd id="convcardPath" data-route={route}>{dmPath(route)}</dd>
							</>
						)}
					</>
				)}
			</dl>
			{!reading && (
				<>
					<p className="field-label" id="convcardUriKind">{addressKind}</p>
					<CopyField id="convcardShared" text={shared} label={addressLabel} />
				</>
			)}
			{conv.type !== "directory" && <TextLine guidance id="convcardReach">{conversationReach(conv)}</TextLine>}
		</div>
	);
}
