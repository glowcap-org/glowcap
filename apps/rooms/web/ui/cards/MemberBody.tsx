// What a member's card says under their name: what is known about them, the
// introduction they wrote, and what the reader can do about them.

import { useCallback, useState } from "react";
import { SESSION_COMMAND_REQUIREMENTS } from "../../../lib/generated/session_content_data.ts";
import { factThisIs, memberDirectMessages, memberProfileLabels } from "../../../lib/text/conversation.ts";
import {
	memberAMember,
	memberCanMessage,
	memberGrantedBy,
	memberManageBridgeIdentity,
	memberMessageDirectly,
	memberNetwork,
	memberNoDirectoryNamed,
	memberNoDirectoryNamedYou,
	memberNoNameYet,
	memberNotReachable,
	memberOf,
	memberPresence,
	memberProfileText,
	memberYou,
	memberYourNames,
} from "../../../lib/text/member_card.ts";
import { Button } from "../controls/Button.tsx";
import { useCommitments, useLeavePage } from "../behavior/commitment.tsx";
import { useAppActs } from "../state/app_acts.ts";
import { useSessionActs } from "../session/acts.ts";
import { useSessionPermission } from "../state/use_state.ts";
import { INTRODUCTION_GROUP } from "../behavior/change_groups.ts";
import { dmSaid } from "./DirectoryFacts.tsx";
import type { MemberView } from "./MemberCard.tsx";
import { MemberProfileEditor } from "./MemberProfileEditor.tsx";

export function MemberBody({ view, presence }: {
	view: MemberView;
	/** How this person is, in the words the mark beside their name draws. */
	presence: string;
}) {
	const canInteract = useSessionPermission("interactWorkspace");
	const app = useAppActs();
	const acts = useSessionActs();
	const commitments = useCommitments();
	const leavePage = useLeavePage("everything");
	const canEditProfile = useSessionPermission(SESSION_COMMAND_REQUIREMENTS.setRoomProfile[0]);
	// A form being written stays up while the room is out of reach, and a save
	// tried then says why it could not.
	const [writing, setWriting] = useState<{ member: string; room: { key: string; name: string } } | null>(null);
	const writingRoom = writing?.member === view.key && writing.room.name === view.room &&
			(view.profileEditorRoom == null || writing.room.key === view.profileEditorRoom.key)
		? writing.room
		: null;
	const editorRoom = writingRoom ?? (canEditProfile ? view.profileEditorRoom : null);
	const key = editorRoom?.key;
	const name = editorRoom?.name;
	const onWriting = useCallback((dirty: boolean) => {
		setWriting(dirty && key != null && name != null ? { member: view.key, room: { key, name } } : null);
	}, [view.key, key, name]);
	const profile = view.room === null ? undefined : view.standing.profile;
	return (
		<>
			{
				/* One well for what is known, the way the directory card holds its
									    locator and facts together: this is all one answer to "who is
									    this", and splitting it would make the reader decide which half
									    they came for. */
			}
			<div className="group well">
				<dl className="dirfacts">
					<dt>{factThisIs}</dt>
					<dd id="membercardIs">
						{view.you ? memberYou : view.room === null ? memberAMember : memberOf(view.room)}
					</dd>
					{
						/* Who granted this name, which is one fact and gets one row.
											    A name and the directory behind it are not two answers: the
											    name exists because that directory granted it, for the
											    length of a connection, and takes it back when the
											    connection ends. Saying it as a name row and a "where" row
											    had the card answer "this directory" twice on the ordinary
											    page that holds one.

											    The directory is a door rather than a label: pressing it
											    opens that directory's conversation. The reader holds one
											    name per directory and somebody else is only ever read
											    through one, so the reader's arm is a list and theirs is a
											    single door. */
					}
					{view.you
						? (
							<>
								<dt>{memberYourNames}</dt>
								<dd id="membercardName">
									{view.grants.length === 0 ? memberNoNameYet : (
										<ul className="membercard-grants">
											{view.grants.map((grant, at) => (
												<li key={grant.id}>
													{grant.nick} on{" "}
													<Button
														id={at === 0 ? "membercardDirectory" : undefined}
														className="membercard-door"
														variant="link"
														onClick={() => leavePage(() => app.showDirectory(grant.id))}
													>
														{grant.where}
													</Button>
												</li>
											))}
										</ul>
									)}
								</dd>
							</>
						)
						: (
							<>
								<dt>{memberGrantedBy}</dt>
								<dd id="membercardName">
									{view.dir === null ? memberNoDirectoryNamed : (
										<Button
											id="membercardDirectory"
											className="membercard-door"
											variant="link"
											onClick={() => leavePage(() => app.showDirectory(view.dir!.id))}
										>
											{view.dirName}
										</Button>
									)}
								</dd>
							</>
						)}
					{profile && (
						<>
							<dt>{memberProfileText.card}</dt>
							<dd className="member-introduction">
								{profile.kind && <span>{memberProfileLabels[profile.kind]}</span>}
								{profile.about && <span dir="auto">{profile.about}</span>}
							</dd>
						</>
					)}
					<dt>{memberPresence}</dt>
					<dd id="membercardHere">{presence}</dd>
					{view.said !== "" && (
						<>
							<dt>{memberNetwork}</dt>
							<dd id="membercardNetwork">{view.said}</dd>
						</>
					)}
					<dt>{memberDirectMessages}</dt>
					{
						/* Two different questions wear this one label, and which one is
								    asked depends on whose card it is. Whether others can reach
								    the reader is the directory card's question, so it is asked
								    there and only read here: that answer knows about a name
								    never granted and a directory that is not connected, and a
								    second copy of it here would eventually tell somebody they
								    are reachable while nothing could arrive. Whether the reader
								    can reach this person is its own question and is answered
								    here. */
					}
					<dd id="membercardReach">
						{view.you
							? view.dir === null ? memberNoDirectoryNamedYou : dmSaid(view.dir)
							: view.reachable
							? memberCanMessage(view.name)
							: memberNotReachable}
					</dd>
				</dl>
			</div>

			{
				/* What the reader can do about this person, in a well of its own so
									    an act never sits among the facts it acts on. The reader's own
									    card offers the identity they hold. Anybody else's offers the
									    line the roster's own button offers, said in words here because
									    a card has room for the sentence a glyph cannot carry. */
			}
			{editorRoom !== null && (
				<MemberProfileEditor
					key={editorRoom.key}
					room={editorRoom.name}
					profile={profile}
					onWriting={onWriting}
					onSave={(kind, about) => acts.setRoomProfile(editorRoom.key, kind, about)}
				/>
			)}
			{canInteract && (view.you
				? view.standing.seat !== undefined && (
					<div className="actions">
						<Button
							id="membercardBridge"
							variant="quiet"
							onClick={() =>
								commitments.request(() => app.aboutConversation("bridge"), {
									only: [INTRODUCTION_GROUP],
								})}
						>
							{memberManageBridgeIdentity(view.bridgeBadge ?? "bridge")}
						</Button>
					</div>
				)
				: view.reachable && (
					<div className="actions">
						<Button
							id="membercardMessage"
							onClick={() =>
								leavePage(() => {
									app.closeLayer("member");
									acts.startDm(view.key);
								})}
						>
							{memberMessageDirectly(view.name)}
						</Button>
					</div>
				))}
		</>
	);
}
