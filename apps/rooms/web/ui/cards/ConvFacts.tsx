// What this conversation is, wherever it is being asked.
//
// The directory card answers for the place this room or line lives on. This
// answers for the conversation itself: what kind of thing it is, how this tab
// reaches it, and the facts a reader would open the title to check. The
// directory's name is the door to that directory's conversation. A room shows
// its held room link below the facts, and a directory shows its address.
// Durable authority for either kind remains visible in the separate Links tab.

import { useLeavePage } from "../behavior/commitment.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import {
	conversationCarries,
	conversationTakesFiles,
	type DmLine,
	peopleHere,
	type SessionConv,
} from "../rooms/conversation.ts";
import { type DirView, saidSession } from "../rooms/directory.ts";
import { useConversationMembers } from "../hooks.ts";
import { useDirectRoute, useRoomBearer } from "../rooms/session_fact.ts";
import { conversationReach, dirConnection, dmPath } from "../content/text.ts";
import { roomLinkTitle } from "../../../lib/text/room_authority.ts";
import {
	factBridgedVia,
	factCarries,
	factCarriesSaid,
	factCopyRoomLink,
	factDirectMessage,
	factDirectory,
	factDirectoryAddress,
	factIrcChannel,
	factLine,
	factLineLimit,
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
	factUpToBytes,
} from "../../../lib/text/conversation_card.ts";
import {
	directoryConnection,
	factCopyAddressFor,
	factLineClosed,
	factLineNotOpen,
	factThisIs,
	factYourName,
} from "../../../lib/text/conversation.ts";
import { grantedNameSaid } from "./DirectoryFacts.tsx";
import { CopyField } from "../controls/Copy.tsx";
import { KeptLink } from "../rooms/KeptLink.tsx";
import { factPending, subjectCopyLink } from "../../../lib/text/controls.ts";
import { Button } from "../controls/Button.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { roomPreset } from "../rooms/room_policy.ts";
import type { RoomPolicy } from "../../../lib/room/policy.ts";

function roomKind(held: boolean, policy: RoomPolicy): string {
	if (held) return factPrivateRoom;
	return roomPreset(policy) === "moderated" ? factModeratedRoom : factPublicRoom;
}

function lineSaid({ state }: DmLine): string {
	if (state === "live") return factLineOpen;
	if (state === "closed") return factLineClosed;
	return factLineNotOpen;
}

export function ConvFacts(
	{ conv, dir, directory, bridgeOrigin = null }: {
		conv: SessionConv;
		dir: DirView | null;
		directory: string;
		bridgeOrigin?: string | null;
	},
) {
	const browser = useRoomsBrowser();
	const leavePage = useLeavePage("everything");
	const rooms = useRoomsSession();
	const roster = useConversationMembers(conv.type === "room" ? conv.key : null);
	const people = conv.type === "room" ? peopleHere(conv, roster) : 0;
	const phase = saidSession(dir);
	const connection = dir == null ? null : dirConnection(phase, dir.statusText);
	const asksLink = conv.type === "room" && conv.held;
	const roomLink = useRoomBearer(asksLink ? conv : null, "link");
	// An open line's path is read from its live session when the card opens,
	// and the row says it is waiting rather than showing the saved choice.
	const route = useDirectRoute(conv.type === "dm" && conv.line.state === "live" ? conv : null);
	// A held room shows its link, and the directory's address only once the
	// session has answered that it keeps no text for one.
	const showsLink = asksLink && !roomLink.none;
	return (
		<div className="group well" data-arrival="fade">
			<dl className="dirfacts">
				<dt>{factThisIs}</dt>
				<dd>
					{conv.type === "room" ? roomKind(conv.held, conv.policy) : factDirectMessage}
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
				<dd>{grantedNameSaid(dir?.saidNick)}</dd>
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
						{/* A room this session is out of says nothing of who is in it. */}
						{conv.membership.state !== "unavailable" && (
							<>
								<dt>{factMembersHere}</dt>
								<dd>{people === 0 ? factPending : factPeopleHere(people)}</dd>
							</>
						)}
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
						{conv.membership.state === "joined" && conv.membershipKind === "participant" &&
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
						{conv.line.state === "live" && !route.none && (
							<>
								<dt>{factPath}</dt>
								{route.value != null
									? <dd id="convcardPath" data-route={route.value}>{dmPath(route.value)}</dd>
									: <dd>{route.refused ?? factPending}</dd>}
							</>
						)}
					</>
				)}
			</dl>
			<p className="field-label" id="convcardUriKind">{showsLink ? roomLinkTitle : factDirectoryAddress}</p>
			{showsLink ? <KeptLink link={roomLink} id="convcardShared" label={factCopyRoomLink} /> : (
				<CopyField
					id="convcardShared"
					text={dir == null ? null : rooms.dirAddress(dir.id)}
					label={factCopyAddressFor(directory)}
				/>
			)}
			<TextLine guidance id="convcardReach">{conversationReach(conv)}</TextLine>
		</div>
	);
}
