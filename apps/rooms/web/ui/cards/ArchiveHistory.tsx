// Conversation-card archive share controls. Incoming offers draw on the DM
// that carried them. A room card names a member and hands a facet over that DM.

import { TextLine } from "../controls/TextLine.tsx";
import { useRef, useState } from "react";
import { archiveShareWith } from "../../../lib/text/controls.ts";
import {
	archiveChoosePeer,
	archiveHistoryTitle,
	archiveNeedsPeer,
	archivePeerAway,
	archiveShareCopy,
	historyReadRefused,
	historyShareRefused,
} from "../../../lib/text/conversation_card.ts";
import {
	archiveDiscardAsk,
	archiveDiscardCommit,
	archiveDiscardKeep,
	archiveDiscardLabel,
	archiveDiscardSay,
	archiveDmLead,
	archiveDoorHint,
	archiveDoorHintOffered,
	archiveDoorOffered,
	archiveDoorOpen,
	archiveDoorWhat,
	archiveHand,
	archiveHanding,
	archiveLastingKept,
	archiveLastingKeptSaid,
	archiveLastingOnce,
	archiveLastingOnceDm,
	archiveLastingOnceRoom,
	archiveLastingTitle,
	archiveOfferedSaid,
	archivePeerHint,
	archivePeerHintNobody,
	archiveRead,
	archiveReading,
	archiveRoomLead,
	archiveSharedWith,
	archiveWhatLine,
	archiveWhatLineSaid,
	archiveWhatStanding,
	archiveWhatStandingSaid,
	archiveWhatTitle,
} from "../../../lib/text/archive.ts";
import type { DmConv, RoomConv } from "../rooms/conversation.ts";
import type { ArchiveShareView } from "../content/archive_model.ts";
import { useShallow } from "zustand/react/shallow";
import { useConversationMembers, useRoomsState } from "../hooks.ts";
import { useArchiveShareBearer } from "../rooms/session_fact.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { Button } from "../controls/Button.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { Icon } from "../controls/icons.tsx";
import { useOpenModal } from "../behavior/modal.ts";
import { Confirm } from "../controls/Confirm.tsx";
import { KeptLink } from "../rooms/KeptLink.tsx";
import { Said } from "../controls/Said.tsx";
import { Field } from "../controls/Field.tsx";
import { identifierField } from "../behavior/field.ts";
import { Input } from "../controls/Input.tsx";
import { Choice, Choices } from "../controls/Choices.tsx";
import { MenuLayer } from "../controls/Menu.tsx";
import { useSuggest } from "../controls/Suggest.tsx";
import { useChangeGroup, useCommitments } from "../behavior/commitment.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useFormSave } from "../behavior/form_save.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";

/** The way in to handing an archive account over. The form behind it is a
 * name, two questions and an act, which is a card's worth of work rather than
 * a row's: the same reason attaching a session opens one from Settings. The
 * sentence here carries whatever is waiting, so an account somebody offered is
 * still noticed without opening anything. */
function ArchiveDoor(
	{ waiting, onOpen }: { waiting: number; onOpen: (from: HTMLElement) => void },
) {
	return (
		<>
			<h3 className="well-title overline" id="convcardArchiveTitle">{archiveHistoryTitle}</h3>
			<div className="group well" role="group" aria-labelledby="convcardArchiveTitle">
				<div className="launch">
					<span className="launch-mark" aria-hidden="true">
						<Icon name="file" size={18} />
					</span>
					<div className="launch-copy">
						<p className="launch-title">
							<span>{archiveDoorWhat}</span>
							{waiting > 0 && <span className="tag">{archiveDoorOffered(waiting)}</span>}
						</p>
						<TextLine guidance>{waiting > 0 ? archiveDoorHintOffered : archiveDoorHint}</TextLine>
					</div>
					<Button
						id="convcardArchiveOpen"
						variant="quiet"
						onClick={(event) => onOpen(event.currentTarget)}
					>
						{archiveDoorOpen}
					</Button>
				</div>
			</div>
		</>
	);
}

/** Whether a handed-over history is read once or stays, asked the same way of a
 * person and of a room. */
function HowLong({ name, once, keeping, canKeep, busy, onChange }: {
	name: string;
	once: string;
	keeping: boolean;
	canKeep: boolean;
	busy: boolean;
	onChange: (lasting: "once" | "kept") => void;
}) {
	return (
		<div className="question">
			<p className="group-label" id={name}>{archiveLastingTitle}</p>
			<Choices labelledBy={name}>
				<Choice
					name={name}
					value="once"
					checked={!keeping}
					disabled={busy}
					onChange={() => onChange("once")}
				>
					<strong>{archiveLastingOnce}</strong>
					{once}
				</Choice>
				<Choice
					name={name}
					value="kept"
					checked={keeping}
					disabled={busy || !canKeep}
					onChange={() => onChange("kept")}
				>
					<strong>{archiveLastingKept}</strong>
					{canKeep ? archiveLastingKeptSaid : <ArchiveNeedsPeer />}
				</Choice>
			</Choices>
		</div>
	);
}

/** What keeping an account lasting takes, with the way to set it up. A peer
 * already chosen has nothing left to choose, so it says why it can't. */
function ArchiveNeedsPeer() {
	const archive = useRoomsState((state) => state.archiveTarget);
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	if (archive.kind === "peer") return archive.status === "denied" ? archive.error : archivePeerAway;
	return (
		<>
			{archiveNeedsPeer} {
				/* Opening Settings closes this card, so it asks about a draft first. */
			}
			<Button
				variant="link"
				onClick={() =>
					commitments.request(() => {
						browser.setSettingsTab("session");
						browser.openSettings();
					})}
			>
				{archiveChoosePeer}
			</Button>
		</>
	);
}

function ArchiveOfferLink({ id }: { id: string }) {
	return <KeptLink link={useArchiveShareBearer(id)} id={`archiveShareLink-${id}`} label={archiveShareCopy} />;
}

function IncomingShares({ shares, shown }: { shares: readonly ArchiveShareView[]; shown: boolean }) {
	if (shares.length === 0) return null;
	return (
		<ul className="entries">
			{shares.map((offered) => <IncomingShare key={offered.id} offered={offered} shown={shown} />)}
		</ul>
	);
}

function IncomingShare({ offered, shown }: { offered: ArchiveShareView; shown: boolean }) {
	const session = useRoomsSession();
	// Discarding drops a capability somebody handed over, and getting it back
	// is theirs to do rather than the reader's. Its two siblings on the room
	// card, the manager and the moderator, both ask before letting one go.
	const [discarding, setDiscarding] = useState(false);
	const read = useAsyncAction(
		() => session.readArchiveShare(offered.id),
		useLateRefusal((why) => historyReadRefused(offered.from, why)),
		shown,
	);
	const reading = read.busy || offered.status === "reading";
	// The share keeps why a read failed. One refused before it began is only
	// this row's to say.
	const why = offered.error || read.why;
	return (
		<li className="entry archive-share-offer">
			<div className="entry-head">
				<span className="entry-name">{offered.from}</span>
				<span className="entry-meta">
					{archiveOfferedSaid(offered.custody, offered.kind, offered.scopeConversation ?? null)}
				</span>
			</div>
			{offered.custody === "durable" && offered.status !== "dropping" && <ArchiveOfferLink id={offered.id} />}
			{why && <Said kind="failure">{why}</Said>}
			{discarding
				? (
					<Confirm
						label={archiveDiscardLabel(offered.from)}
						say={archiveDiscardSay(offered.from)}
						keep={archiveDiscardKeep}
						commit={archiveDiscardCommit}
						onKeep={() => setDiscarding(false)}
						onCommit={() => {
							setDiscarding(false);
							session.dropArchiveShare(offered.id);
						}}
					/>
				)
				: (
					<div className="actions">
						<Button
							className="archive-share-drop"
							variant="quiet"
							busy={offered.status === "dropping"}
							disabled={reading}
							onClick={() => setDiscarding(true)}
						>
							{archiveDiscardAsk}
						</Button>
						<Button
							className="archive-share-read"
							busy={reading}
							disabled={offered.status === "dropping"}
							busyLabel={archiveReading}
							onClick={() => void read.run()}
						>
							{archiveRead}
						</Button>
					</div>
				)}
		</li>
	);
}

export function DmArchiveHistory({ conv }: { conv: DmConv }) {
	const shares = useRoomsState(
		useShallow((state) => state.archiveShares.filter((share) => share.conversationKey === conv.key)),
	);
	const session = useRoomsSession();
	const openModalFrom = useOpenModal();
	const archive = useRoomsState((state) => state.archiveTarget);
	const [open, setOpen] = useState(false);
	const [lasting, setLasting] = useState<"once" | "kept">("once");
	const [shared, setShared] = useState(false);
	// The same closed answer as a room's, for the same reason: only an archive
	// peer can mint a link somebody else keeps.
	const canKeep = archive.kind === "peer" && archive.status === "connected";
	const keeping = canKeep && lasting === "kept";
	const hand = useAsyncAction(
		async () => {
			setShared(false);
			const refused =
				await (keeping ? session.offerDurableArchive(conv.key) : session.shareArchiveHistory(conv.key));
			setShared(refused === "");
			return refused;
		},
		useLateRefusal((why) => historyShareRefused(conv.id, why)),
		open,
	);
	const reopen = () => {
		hand.clear();
		setOpen(true);
	};
	return (
		<>
			<ArchiveDoor waiting={shares.length} onOpen={(from) => openModalFrom(from, reopen)} />
			<Submodal
				title={archiveHistoryTitle}
				titleId="convcardArchiveCardTitle"
				className="archive-history-modal"
				open={open}
				onClose={() => setOpen(false)}
			>
				<p className="lead guidance">{archiveDmLead(conv.id)}</p>
				<HowLong
					name="convcardArchiveDmLasting"
					once={archiveLastingOnceDm}
					keeping={keeping}
					canKeep={canKeep}
					busy={hand.busy}
					onChange={setLasting}
				/>
				<div className="actions">
					<Button
						id="convcardShareArchive"
						busy={hand.busy}
						busyLabel={archiveHanding}
						onClick={() => void hand.run()}
					>
						{archiveHand}
					</Button>
				</div>
				{shared && <Said id="convcardArchiveSaid" kind="success">{archiveSharedWith(conv.id)}</Said>}
				{hand.why !== "" && <Said id="convcardArchiveSaid" kind="failure">{hand.why}</Said>}
				<IncomingShares shares={shares} shown={open} />
			</Submodal>
		</>
	);
}

export function RoomArchiveHistory({ conv, you }: { conv: RoomConv; you: string }) {
	const session = useRoomsSession();
	const openModalFrom = useOpenModal();
	const roster = useConversationMembers(conv.key);
	const archive = useRoomsState((state) => state.archiveTarget);
	const [open, setOpen] = useState(false);
	const [peer, setPeer] = useState("");
	const [records, setRecords] = useState<"line" | "standing">("line");
	const [lasting, setLasting] = useState<"once" | "kept">("once");
	const [shared, setShared] = useState("");
	// The account travels over a direct message, so the names worth suggesting
	// are the ones in this room that can receive one. Offering the whole roster
	// suggested people the send would refuse.
	const dmable = useRoomsState((state) => state.dirs.get(conv.dir)?.dmablePeers);
	const members = [...roster.keys()].filter((name) => name !== you && dmable?.has(name.toLowerCase()) === true);
	// A link somebody keeps is a publication the archive peer mints and can
	// take back on its own. The built-in session archive mints none, so that
	// answer is closed rather than offered and refused.
	const canKeep = archive.kind === "peer" && archive.status === "connected";
	const keeping = canKeep && lasting === "kept";
	const { save: hand, settling } = useFormSave(
		async () => {
			setShared("");
			const refused =
				await (keeping
					? session.offerDurableArchive(conv.key, peer, records)
					: session.shareArchiveHistory(conv.key, peer, records));
			if (refused === "") setShared(peer.trim());
			return refused;
		},
		(why) => historyShareRefused(peer.trim(), why),
		open,
	);
	useChangeGroup("conversation-archive-share", {
		// A name the history already went to is nothing unsaved.
		dirty: peer !== "" && peer.trim() !== shared,
		discard: () => {
			setPeer("");
			hand.clear();
		},
		settling,
		reveal: () => setOpen(true),
	});
	// The name is finished the way the rail finishes a member's name.
	const peerField = useRef<HTMLInputElement>(null);
	const peerWrap = useRef<HTMLDivElement>(null);
	const peerOffered = useRef<HTMLDivElement>(null);
	const suggest = useSuggest({
		id: "convcardArchivePeer",
		label: archiveShareWith,
		offers: members,
		value: peer,
		sigil: "@",
		held: hand.busy,
		onTake: (name) => {
			setPeer(name);
			hand.clear();
			peerField.current?.focus();
		},
	});
	return (
		<>
			<ArchiveDoor waiting={0} onOpen={(from) => openModalFrom(from, () => setOpen(true))} />
			<Submodal
				title={archiveHistoryTitle}
				titleId="convcardRoomArchiveCardTitle"
				className="archive-history-modal"
				open={open}
				onClose={() => setOpen(false)}
			>
				<p className="lead guidance">{archiveRoomLead}</p>
				<form
					id="convcardArchiveForm"
					onSubmit={(event) => {
						event.preventDefault();
						if (peer.trim() !== "") void hand.run();
					}}
				>
					<Field
						id="convcardArchivePeer"
						label={archiveShareWith}
						hint={members.length === 0 ? archivePeerHintNobody : archivePeerHint}
						said={hand.why}
					>
						{(wiring) => (
							<div ref={peerWrap}>
								<Input
									ref={peerField}
									id={wiring.id}
									enterKeyHint="go"
									{...identifierField}
									{...suggest.aria}
									{...suggest.caret}
									placeholder={members[0] ?? "alice"}
									value={peer}
									busy={hand.busy}
									onChange={(event) => {
										setPeer(event.currentTarget.value);
										hand.clear();
										suggest.typed();
									}}
									onKeyDown={(event) => {
										suggest.keyDown(event);
									}}
									aria-describedby={wiring.describedBy}
									aria-invalid={wiring.invalid}
								/>
								{suggest.list !== null && (
									<MenuLayer holder={peerWrap} layer={peerOffered} className="field-offers">
										{suggest.list}
									</MenuLayer>
								)}
							</div>
						)}
					</Field>
				</form>
				<div className="question">
					<p className="group-label" id="convcardArchiveWhat">{archiveWhatTitle}</p>
					<Choices labelledBy="convcardArchiveWhat">
						<Choice
							name="convcardArchiveWhat"
							value="line"
							checked={records === "line"}
							disabled={hand.busy}
							onChange={() => setRecords("line")}
						>
							<strong>{archiveWhatLine}</strong>
							{archiveWhatLineSaid}
						</Choice>
						<Choice
							name="convcardArchiveWhat"
							value="standing"
							checked={records === "standing"}
							disabled={hand.busy}
							onChange={() => setRecords("standing")}
						>
							<strong>{archiveWhatStanding}</strong>
							{archiveWhatStandingSaid}
						</Choice>
					</Choices>
				</div>
				<HowLong
					name="convcardArchiveLasting"
					once={archiveLastingOnceRoom}
					keeping={keeping}
					canKeep={canKeep}
					busy={hand.busy}
					onChange={setLasting}
				/>
				<div className="actions">
					<Button
						id="convcardShareArchive"
						type="submit"
						form="convcardArchiveForm"
						busy={hand.busy}
						disabled={peer.trim() === ""}
					>
						{archiveHand}
					</Button>
				</div>
				{shared !== "" && hand.why === "" && (
					<Said id="convcardArchiveSaid" kind="success">{archiveSharedWith(shared)}</Said>
				)}
			</Submodal>
		</>
	);
}
