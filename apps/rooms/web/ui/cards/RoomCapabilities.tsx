// A room's moderation authorities and the operations they make possible.
//
// The application-wide Operations page supplied the useful shape, not this
// layout: possession is a visible fact, taking a capability is an explicit
// act, and only operations backed by a capability held are offered.
// A local room moderator can remove members. An IRC gateway holder can retire
// one exact bridge it administers. The tab shows only the powers this session
// actually holds, without treating the broader gateway as room stewardship.

import { Link, useLocation, useNavigate } from "react-router";
import { useRoomBearer } from "../session_fact.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import { opsAddress, paneForCap } from "../ops/panes.ts";
import { Input } from "../Input.tsx";
import {
	bridgeHasNoManagerAfter,
	bridgeHasNoManagerLead,
	bridgeHasNoManagerLink,
	roomAuthorityModerate,
	roomAuthorityModerateHeld,
	roomAuthorityModerateNotHeld,
	roomAuthorityModerateViaManager,
	roomAuthoritySubject,
	roomAuthoritySubjectHeld,
	roomAuthoritySubjectNotOffered,
	roomAuthorityTitle,
	roomCapabilitiesLead,
	roomCapabilitiesTitle,
	roomDiscardCapability,
	roomKeepCapability,
	roomKeepLink,
	roomKeepManagement,
	roomKeepRegistration,
	roomLinkCopy,
	roomLinkCreate,
	roomLinkCreateHint,
	roomLinkCreating,
	roomLinkHeldHint,
	roomLinkRevoke,
	roomLinkRevokeAsk,
	roomLinkRevoked,
	roomLinkRevokeSay,
	roomLinkSave,
	roomLinkSaveHint,
	roomLinkSaving,
	roomLinkTitle,
	roomManagementTitle,
	roomManagerCopy,
	roomManagerDiscard,
	roomManagerDiscardAsk,
	roomManagerDiscarded,
	roomManagerDiscardSay,
	roomManagerHeldHint,
	roomManagerRecover,
	roomManagerRecoverHint,
	roomManagerSourceOwned,
	roomManagerTake,
	roomManagerTakeCommit,
	roomManagerTakeHint,
	roomModerationRevokeAll,
	roomModerationRevokeAllSay,
	roomModeratorCopy,
	roomModeratorDiscard,
	roomModeratorDiscardAsk,
	roomModeratorDiscarded,
	roomModeratorDiscardSay,
	roomModeratorHeldHint,
	roomModeratorIssue,
	roomModeratorIssuing,
	roomModeratorKind,
	roomModeratorRevokeAllAsk,
	roomModeratorRevokedAll,
	roomModeratorTake,
	roomModeratorTakeCommit,
	roomModeratorTakeHint,
	roomModeratorTaking,
	roomNameReleaseAsk,
	roomNameReleased,
	roomNameReleaseLabel,
	roomNameReleaseSay,
	roomReleaseName,
	roomRevokeAuthority,
	roomRevokeModerator,
} from "../../../lib/text/room_authority.ts";
import { linksNotShownHere, roomLinkHandedHint, roomLinkNoneHint } from "../../../lib/text/room_link_answers.ts";
import { sturdyrefPlaceholder } from "../../../lib/text/controls.ts";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { KeptLink } from "../KeptLink.tsx";
import { Field } from "../Field.tsx";
import { addressField } from "../field.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useCommitments } from "../commitment.tsx";
import { landsHere } from "../lands_here.ts";
import { Said } from "../Said.tsx";
import type { RoomConv } from "../conversation.ts";
import { PRESENTATION, useProgress } from "../presentation.ts";
import { RoomRecovery } from "./RoomRecovery.tsx";
import { roomReturning } from "../store/rooms.ts";
import { roomIsListed } from "../room_policy.ts";
import { RoomAccessControl } from "./RoomAccess.tsx";
import { useRoomCapabilityActs } from "../room_capability_acts.ts";

export function RoomCapabilities(
	{ conv, available, authoritySource }: {
		conv: RoomConv;
		available: boolean;
		authoritySource: "local" | "foreign" | "bridge" | "unknown";
	},
) {
	const session = useRoomsSession();
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const { pathname } = useLocation();
	const navigate = useNavigate();
	const {
		running,
		said,
		forget,
		claimSteward,
		takeSteward,
		directoryOperatorPossessed,
		directoryOperatorCanManage,
		managerPasted,
		setManagerPasted,
		pasted,
		setPasted,
		confirming,
		ask,
		authorityWorking,
		held,
		managerHeld,
		canRevoke,
		changePolicy,
		managerTakeShown,
		stewardTakeShown,
		takeManager,
		recoverManager,
		createLink,
		changeAuthority,
		roomToken,
		managerToken,
		stewardToken,
		revokeAuthority,
	} = useRoomCapabilityActs(conv, authoritySource);
	// The strings themselves stay out of the store; the card reads each from
	// the session as it draws, so a copy field shows the current one.
	const roomLink = useRoomBearer(conv, "link");
	const managerLink = useRoomBearer(conv, "manager");
	const moderatorLink = useRoomBearer(conv, "steward");
	// A view that may not share links says so in each well in place of the
	// link. Otherwise a room handed over by /invite is held as a live reference
	// with no link text behind it, so the room link well draws from the string
	// the session can read, not from the access the row holds. The well has its
	// full shape while that read is on its way, since most answer with a link.
	const sharing = useManagedSession().permits("shareCustody");
	const roomLinkHeld = conv.linkToken != null && (!sharing || !roomLink.none);
	const notShown = <p className="hint guidance">{linksNotShownHere}</p>;
	// Rooms goes back into a room by itself, after its link is replaced for one,
	// so the way back is offered once that has taken too long or cannot work.
	const returning = !available && roomReturning(conv);
	const overdue = useProgress(returning, PRESENTATION.connection);

	return (
		<div className="group" role="group" aria-label={roomCapabilitiesTitle}>
			{(managerTakeShown || stewardTakeShown) && (
				<p className="lead guidance" id="convcardLinksLead">{roomCapabilitiesLead}</p>
			)}
			<h3 className="well-title overline" id="convcardManagerTitle">{roomManagementTitle}</h3>
			<div className="group well" role="group" aria-labelledby="convcardManagerTitle">
				{conv.managerToken == null
					? !managerTakeShown
						? (
							<p className="hint guidance">
								{bridgeHasNoManagerLead} {
									/* The card is a layer over the page, and a route change under it
								    leaves it standing: the address would move to IRC operations
								    while the reader was still looking at the room. Put it away as
								    the link is taken, once it has asked about a draft it holds,
								    the way Operations closes Settings before it navigates. */
								}
								<Link
									to={opsAddress(paneForCap("irc"))}
									onClick={(press) => {
										if (!landsHere(press)) return;
										press.preventDefault();
										// Over that page already, only the card goes.
										const bridges = opsAddress(paneForCap("irc"));
										const there = pathname === bridges;
										commitments.request(() => {
											browser.closeAboutConversation();
											if (!there) return navigate(bridges);
										}, there ? {} : { leaving: "everything" });
									}}
								>
									{bridgeHasNoManagerLink}
								</Link>
								{bridgeHasNoManagerAfter}
							</p>
						)
						: (
							<form
								className="group"
								onSubmit={(event) => {
									event.preventDefault();
									if (managerPasted !== "") takeManager();
								}}
							>
								<Field
									id="convcardManagerTake"
									label={roomManagerTake}
									hint={roomManagerTakeHint}
									said={said["take-manager"]}
								>
									{(wiring) => (
										<Input
											id={wiring.id}
											value={managerPasted}
											onChange={(event) => {
												setManagerPasted(event.currentTarget.value);
												forget("take-manager");
											}}
											{...addressField}
											placeholder={sturdyrefPlaceholder}
											aria-describedby={wiring.describedBy}
											aria-invalid={wiring.invalid}
											busy={running === "take-manager"}
											disabled={!available || authorityWorking}
										/>
									)}
								</Field>
								<div className="actions">
									<Button
										type="submit"
										busy={running === "take-manager"}
										disabled={!available || authorityWorking || managerPasted.trim() === ""}
									>
										{roomManagerTakeCommit}
									</Button>
								</div>
								{directoryOperatorCanManage && (
									<>
										<p className="hint guidance">{roomManagerRecoverHint}</p>
										<div className="actions">
											<Button
												id="convcardManagerRecover"
												type="button"
												variant="quiet"
												busy={running === "recover-manager"}
												disabled={!available || authorityWorking}
												onClick={recoverManager}
											>
												{roomManagerRecover}
											</Button>
										</div>
										{said["recover-manager"] && (
											<Said id="convcardManagerRecoverSaid" kind="failure">
												{said["recover-manager"]}
											</Said>
										)}
									</>
								)}
								{directoryOperatorPossessed && !directoryOperatorCanManage && (
									<p className="hint guidance">{roomManagerSourceOwned}</p>
								)}
							</form>
						)
					: (
						<>
							{sharing
								? <KeptLink link={managerLink} id="convcardManager" label={roomManagerCopy} />
								: notShown}
							<p className="hint guidance">{roomManagerHeldHint}</p>
							{managerToken !== null && (
								<>
									{confirming?.act === "drop-manager" && confirming.token === managerToken
										? (
											<Confirm
												label={roomManagerDiscard}
												say={roomManagerDiscardSay}
												keep={roomKeepManagement}
												commit={roomDiscardCapability}
												busy={running === "drop-manager"}
												onKeep={() => ask(null)}
												onCommit={() =>
													changeAuthority(
														confirming,
														() => session.dropRoomManager(conv.key, confirming.token),
														roomManagerDiscarded,
													)}
											/>
										)
										: confirming?.act === "unregister-room" && confirming.token === managerToken
										? (
											<Confirm
												label={roomNameReleaseLabel(conv.id)}
												say={roomNameReleaseSay}
												keep={roomKeepRegistration}
												commit={roomReleaseName}
												busy={running === "unregister-room"}
												onKeep={() => ask(null)}
												onCommit={() =>
													changeAuthority(
														confirming,
														() => session.unregisterManagedRoom(conv.key),
														roomNameReleased(conv.id),
													)}
											/>
										)
										: (
											<div className="actions">
												<Button
													id="convcardManagerDropAsk"
													variant="quiet"
													disabled={authorityWorking}
													onClick={() => ask({ act: "drop-manager", token: managerToken })}
												>
													{roomManagerDiscardAsk}
												</Button>
												{roomIsListed(conv.policy) && (
													<Button
														id="convcardUnregisterAsk"
														variant="quiet"
														disabled={authorityWorking}
														onClick={() =>
															ask({
																act: "unregister-room",
																token: managerToken,
															})}
													>
														{roomNameReleaseAsk}
													</Button>
												)}
											</div>
										)}
									{said["drop-manager"] && <Said kind="failure">{said["drop-manager"]}</Said>}
									{said["unregister-room"] && <Said kind="failure">{said["unregister-room"]}</Said>}
								</>
							)}
						</>
					)}
			</div>
			{conv.managerToken != null && (
				<RoomAccessControl
					policy={conv.policy}
					busy={running === "policy"}
					disabled={!available || authorityWorking}
					said={said.policy}
					onChange={changePolicy}
				/>
			)}
			{!available && (!returning || overdue) && <RoomRecovery conv={conv} blocked={authorityWorking} />}
			<h3 className="well-title overline" id="convcardRoomLinkTitle">{roomLinkTitle}</h3>
			<div className="group well" role="group" aria-labelledby="convcardRoomLinkTitle">
				{!roomLinkHeld
					? (
						<>
							<p className="hint guidance" id="convcardRoomLinkHint">
								{managerHeld
									? roomLinkCreateHint
									: authoritySource === "bridge"
									? roomLinkSaveHint
									: conv.linkToken !== undefined
									? roomLinkHandedHint
									: roomLinkNoneHint}
							</p>
							{(managerHeld || authoritySource === "bridge") && (
								<div className="actions">
									<Button
										id="convcardCreateRoomLink"
										busy={running === "link"}
										disabled={!available || authorityWorking}
										aria-describedby="convcardRoomLinkHint"
										onClick={createLink}
									>
										{running === "link"
											? authoritySource === "bridge" ? roomLinkSaving : roomLinkCreating
											: authoritySource === "bridge"
											? roomLinkSave
											: roomLinkCreate}
									</Button>
								</div>
							)}
							{said.link && <Said id="convcardRoomLinkSaid" kind="failure">{said.link}</Said>}
						</>
					)
					: (
						<>
							{sharing
								? <KeptLink link={roomLink} id="convcardRoomLink" label={roomLinkCopy} />
								: notShown}
							<p className="hint guidance" id="convcardRoomLinkHint">{roomLinkHeldHint}</p>
							{canRevoke && roomToken !== null && (
								<>
									{confirming?.act === "revoke-room" && confirming.token === roomToken
										? (
											<Confirm
												label={roomLinkRevoke}
												say={roomLinkRevokeSay}
												keep={roomKeepLink}
												commit={roomRevokeAuthority}
												busy={running === "revoke-room"}
												onKeep={() => ask(null)}
												onCommit={() =>
													changeAuthority(
														confirming,
														() => revokeAuthority("room", confirming.token),
														roomLinkRevoked,
													)}
											/>
										)
										: (
											<div className="actions">
												<Button
													id="convcardRoomLinkRevokeAsk"
													variant="quiet"
													disabled={authorityWorking}
													onClick={() => ask({ act: "revoke-room", token: roomToken })}
												>
													{roomLinkRevokeAsk}
												</Button>
											</div>
										)}
									{said["revoke-room"] && <Said kind="failure">{said["revoke-room"]}</Said>}
								</>
							)}
						</>
					)}
			</div>
			<h3 className="well-title overline" id="convcardRoomAuthorityTitle">{roomAuthorityTitle}</h3>
			<div className="group well" role="group" aria-labelledby="convcardRoomAuthorityTitle">
				<dl className="dirfacts">
					<dt>{roomAuthoritySubject}</dt>
					<dd>{conv.grants.has("subject") ? roomAuthoritySubjectHeld : roomAuthoritySubjectNotOffered}</dd>
					<dt>{roomAuthorityModerate}</dt>
					<dd>
						{held
							? roomAuthorityModerateHeld
							: managerHeld
							? roomAuthorityModerateViaManager
							: roomAuthorityModerateNotHeld}
					</dd>
				</dl>
				{stewardTakeShown && managerHeld && (
					<div className="actions">
						<Button
							id="convcardStewardClaim"
							/* The alternative route, beside the paste form's own submit below:
							   the room manager's well pairs them the same way, its form
							   carrying the solid act and `convcardManagerRecover` the quiet
							   one. Two solid buttons in one well ask the reader to choose
							   between two shouts. */
							variant="quiet"
							busy={running === "claim-steward"}
							disabled={authorityWorking}
							onClick={claimSteward}
						>
							{running === "claim-steward" ? roomModeratorIssuing : roomModeratorIssue}
						</Button>
					</div>
				)}
				{said["claim-steward"] && <Said id="convcardStewardSaid" kind="failure">{said["claim-steward"]}</Said>}
				{stewardTakeShown && (
					<form
						className="group"
						onSubmit={(event) => {
							event.preventDefault();
							if (pasted !== "") takeSteward();
						}}
					>
						<Field
							id="convcardStewardTake"
							label={roomModeratorTake}
							hint={roomModeratorTakeHint}
							said={said["take-steward"]}
						>
							{(wiring) => (
								<Input
									id={wiring.id}
									name="steward"
									enterKeyHint="go"
									value={pasted}
									onChange={(event) => {
										setPasted(event.target.value);
										forget("take-steward");
									}}
									{...addressField}
									placeholder={sturdyrefPlaceholder}
									aria-describedby={wiring.describedBy}
									aria-invalid={wiring.invalid}
									busy={running === "take-steward"}
									disabled={!available || authorityWorking}
								/>
							)}
						</Field>
						<div className="actions">
							<Button
								type="submit"
								busy={running === "take-steward"}
								disabled={!available || authorityWorking || pasted.trim() === ""}
							>
								{running === "take-steward" ? roomModeratorTaking : roomModeratorTakeCommit}
							</Button>
						</div>
					</form>
				)}
				{conv.stewardToken !== undefined && (
					<>
						<p className="field-label" id="convcardStewardKind">{roomModeratorKind}</p>
						{sharing
							? <KeptLink link={moderatorLink} id="convcardSteward" label={roomModeratorCopy} />
							: notShown}
						<p className="hint guidance" id="convcardStewardHint">{roomModeratorHeldHint}</p>
						{stewardToken !== null && (
							<>
								{confirming?.act === "drop-steward" && confirming.token === stewardToken
									? (
										<Confirm
											label={roomModeratorDiscard}
											say={roomModeratorDiscardSay}
											keep={roomKeepCapability}
											commit={roomDiscardCapability}
											busy={running === "drop-steward"}
											onKeep={() => ask(null)}
											onCommit={() =>
												changeAuthority(
													confirming,
													() => session.dropRoomModerator(conv.key, confirming.token),
													roomModeratorDiscarded,
												)}
										/>
									)
									: confirming?.act === "revoke-steward" && confirming.token === stewardToken
									? (
										<Confirm
											label={roomModerationRevokeAll}
											say={roomModerationRevokeAllSay}
											keep={roomKeepCapability}
											commit={roomRevokeModerator}
											busy={running === "revoke-steward"}
											onKeep={() => ask(null)}
											onCommit={() =>
												changeAuthority(
													confirming,
													() => revokeAuthority("steward", confirming.token),
													roomModeratorRevokedAll,
												)}
										/>
									)
									: (
										<div className="actions">
											<Button
												id="convcardStewardDropAsk"
												variant="quiet"
												disabled={authorityWorking}
												onClick={() => ask({ act: "drop-steward", token: stewardToken })}
											>
												{roomModeratorDiscardAsk}
											</Button>
											{canRevoke && (
												<Button
													id="convcardStewardRevokeAsk"
													variant="quiet"
													disabled={authorityWorking}
													onClick={() => ask({ act: "revoke-steward", token: stewardToken })}
												>
													{roomModeratorRevokeAllAsk}
												</Button>
											)}
										</div>
									)}
								{said["drop-steward"] && <Said kind="failure">{said["drop-steward"]}</Said>}
								{said["revoke-steward"] && <Said kind="failure">{said["revoke-steward"]}</Said>}
							</>
						)}
					</>
				)}
			</div>
		</div>
	);
}
