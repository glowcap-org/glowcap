// What the History card asks, and what others offered. The card around it
// (`ArchiveHistory.tsx`) holds the answers and the press that sends them.

import { useRef, useState } from "react";
import {
	archiveChoosePeer,
	archiveNeedsPeer,
	archivePeerAway,
	archiveShareCopy,
	archiveShareWith,
	historyReadRefused,
} from "../../../lib/text/conversation_card.ts";
import {
	archiveDiscardAsk,
	archiveDiscardCommit,
	archiveDiscardKeep,
	archiveDiscardLabel,
	archiveDiscardSay,
	archiveDmLead,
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
import type { ArchiveShareView } from "../state/chat/archive_model.ts";
import type { ActionView } from "../behavior/async_action.ts";
import type { ArchiveDraft, Lasting } from "./ArchiveHistory.tsx";
import { useRoomsState } from "../state/use_state.ts";
import { useArchiveShareBearer } from "../rooms/session_fact.ts";
import { useSessionActs } from "../session/acts.ts";
import { useAppActs } from "../state/app_acts.ts";
import { Button } from "../controls/Button.tsx";
import { Confirm } from "../controls/Confirm.tsx";
import { KeptLink } from "../rooms/KeptLink.tsx";
import { Said } from "../controls/Said.tsx";
import { Field } from "../controls/Field.tsx";
import { identifierField } from "../behavior/field.ts";
import { Input } from "../controls/Input.tsx";
import { Choice, Choices } from "../controls/Choices.tsx";
import { MenuLayer } from "../controls/Menu.tsx";
import { useSuggest } from "../controls/Suggest.tsx";
import { useCommitments } from "../behavior/commitment.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";

/** Whether a handed-over history is read once or stays, asked the same way of a
 * person and of a room. */
function HowLong({ name, once, keeping, canKeep, busy, onChange }: {
	name: string;
	once: string;
	keeping: boolean;
	canKeep: boolean;
	busy: boolean;
	onChange: (lasting: Lasting) => void;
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
	const app = useAppActs();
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
						app.setSettingsTab("session");
						app.openSettings();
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
	const acts = useSessionActs();
	// Discarding drops a capability somebody handed over, and getting it back
	// is theirs to do rather than the reader's. Its two siblings on the room
	// card, the manager and the moderator, both ask before letting one go.
	const [discarding, setDiscarding] = useState(false);
	const read = useAsyncAction(
		() => acts.readArchiveShare(offered.id),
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
							acts.dropArchiveShare(offered.id);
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

/** What every history form takes from its card. */
interface HandedOver {
	/** Whether an archive peer is here to mint a link somebody else keeps. */
	canKeep: boolean;
	keeping: boolean;
	hand: ActionView<[]>;
	/** Who the history last went to, or empty. */
	shared: string;
}

export function DmHistoryForm({ name, shares, open, canKeep, keeping, hand, shared, onLasting }: HandedOver & {
	name: string;
	shares: readonly ArchiveShareView[];
	open: boolean;
	onLasting: (lasting: Lasting) => void;
}) {
	return (
		<>
			<p className="lead guidance">{archiveDmLead(name)}</p>
			<HowLong
				name="convcardArchiveDmLasting"
				once={archiveLastingOnceDm}
				keeping={keeping}
				canKeep={canKeep}
				busy={hand.busy}
				onChange={onLasting}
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
			<Handed hand={hand} shared={shared} />
			<IncomingShares shares={shares} shown={open} />
		</>
	);
}

export function RoomHistoryForm({ members, draft, onDraft, canKeep, keeping, hand, shared }: HandedOver & {
	/** Who in the room can receive the history. */
	members: readonly string[];
	draft: ArchiveDraft;
	onDraft: (draft: ArchiveDraft) => void;
}) {
	// The name is finished the way the rail finishes a member's name.
	const peerField = useRef<HTMLInputElement>(null);
	const peerWrap = useRef<HTMLDivElement>(null);
	const peerOffered = useRef<HTMLDivElement>(null);
	const suggest = useSuggest({
		id: "convcardArchivePeer",
		label: archiveShareWith,
		offers: members,
		value: draft.peer,
		sigil: "@",
		held: hand.busy,
		onTake: (name) => {
			onDraft({ ...draft, peer: name });
			hand.clear();
			peerField.current?.focus();
		},
	});
	return (
		<>
			<p className="lead guidance">{archiveRoomLead}</p>
			<form
				id="convcardArchiveForm"
				onSubmit={(event) => {
					event.preventDefault();
					if (draft.peer.trim() !== "") void hand.run();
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
								value={draft.peer}
								busy={hand.busy}
								onChange={(event) => {
									onDraft({ ...draft, peer: event.currentTarget.value });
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
						checked={draft.records === "line"}
						disabled={hand.busy}
						onChange={() => onDraft({ ...draft, records: "line" })}
					>
						<strong>{archiveWhatLine}</strong>
						{archiveWhatLineSaid}
					</Choice>
					<Choice
						name="convcardArchiveWhat"
						value="standing"
						checked={draft.records === "standing"}
						disabled={hand.busy}
						onChange={() => onDraft({ ...draft, records: "standing" })}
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
				onChange={(lasting) => onDraft({ ...draft, lasting })}
			/>
			<div className="actions">
				<Button
					id="convcardShareArchive"
					type="submit"
					form="convcardArchiveForm"
					busy={hand.busy}
					disabled={draft.peer.trim() === ""}
				>
					{archiveHand}
				</Button>
			</div>
			{hand.why === "" && <Handed hand={hand} shared={shared} />}
		</>
	);
}

/** How the last press ended. */
function Handed({ hand, shared }: Pick<HandedOver, "hand" | "shared">) {
	if (hand.why !== "") return <Said id="convcardArchiveSaid" kind="failure">{hand.why}</Said>;
	return shared !== "" && <Said id="convcardArchiveSaid" kind="success">{archiveSharedWith(shared)}</Said>;
}
