// Conversation-card archive share controls. Incoming offers draw on the DM
// that carried them. A room card names a member and hands a facet over that DM.
// The card holds the answers and the press, which go on after it closes. The
// form (`ArchiveHistoryForm.tsx`) loads as its own part.

import { type ReactNode, useState } from "react";
import { archiveHistoryTitle, historyShareRefused } from "../../../lib/text/conversation_card.ts";
import {
	archiveDoorHint,
	archiveDoorHintOffered,
	archiveDoorOffered,
	archiveDoorOpen,
	archiveDoorWhat,
} from "../../../lib/text/archive.ts";
import type { DmConv, RoomConv } from "../state/chat/conversation.ts";
import { useShallow } from "zustand/react/shallow";
import { useConversationMembers, useRoomsState } from "../state/use_state.ts";
import { useSessionActs } from "../session/acts.ts";
import { Button } from "../controls/Button.tsx";
import { Icon } from "../controls/icons.tsx";
import { LatePart } from "../controls/Loading.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { TextLine } from "../controls/TextLine.tsx";
import { useOpenModal } from "../behavior/modal.ts";
import { useChangeGroup } from "../behavior/commitment.tsx";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useFormSave } from "../behavior/form_save.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { arriving, kept } from "../behavior/lazy.ts";

/** What the card asks, once a reader opens it. */
const loadHistoryForm = kept(() => import("./ArchiveHistoryForm.tsx"));

const DmHistoryForm = arriving(loadHistoryForm, (module) => module.DmHistoryForm);
const RoomHistoryForm = arriving(loadHistoryForm, (module) => module.RoomHistoryForm);

/** Whether a handed-over history is read once or stays. */
export type Lasting = "once" | "kept";

/** Who a room's history goes to, and how. */
export interface ArchiveDraft {
	readonly peer: string;
	readonly records: "line" | "standing";
	readonly lasting: Lasting;
}

/** A link somebody keeps is a publication the archive peer mints and can take
 * back on its own. The built-in session archive mints none, so without a peer
 * that answer is closed rather than offered and refused. */
const useCanKeep = () =>
	useRoomsState(({ archiveTarget }) => archiveTarget.kind === "peer" && archiveTarget.status === "connected");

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

/** The way in, and the card it opens over the conversation's own. */
function ArchiveCard({ waiting, open, onOpen, onClose, children }: {
	waiting: number;
	open: boolean;
	onOpen: () => void;
	onClose: () => void;
	children: ReactNode;
}) {
	const openModalFrom = useOpenModal();
	return (
		<>
			<ArchiveDoor waiting={waiting} onOpen={(from) => openModalFrom(from, onOpen)} />
			<Submodal
				title={archiveHistoryTitle}
				titleId="convcardArchiveCardTitle"
				className="archive-history-modal"
				open={open}
				onClose={onClose}
			>
				<LatePart what={archiveHistoryTitle}>
					{children}
				</LatePart>
			</Submodal>
		</>
	);
}

export function DmArchiveHistory({ conv }: { conv: DmConv }) {
	const shares = useRoomsState(
		useShallow((state) => state.archiveShares.filter((share) => share.conversationKey === conv.key)),
	);
	const acts = useSessionActs();
	const [open, setOpen] = useState(false);
	const [lasting, setLasting] = useState<Lasting>("once");
	const [shared, setShared] = useState("");
	const canKeep = useCanKeep();
	const keeping = canKeep && lasting === "kept";
	const hand = useAsyncAction(
		async () => {
			setShared("");
			const refused = await (keeping ? acts.offerDurableArchive(conv.key) : acts.shareArchiveHistory(conv.key));
			if (refused === "") setShared(conv.id);
			return refused;
		},
		useLateRefusal((why) => historyShareRefused(conv.id, why)),
		open,
	);
	return (
		<ArchiveCard
			waiting={shares.length}
			open={open}
			onOpen={() => {
				hand.clear();
				setOpen(true);
			}}
			onClose={() => setOpen(false)}
		>
			<DmHistoryForm
				name={conv.id}
				shares={shares}
				open={open}
				canKeep={canKeep}
				keeping={keeping}
				hand={hand}
				shared={shared}
				onLasting={setLasting}
			/>
		</ArchiveCard>
	);
}

export function RoomArchiveHistory({ conv, you }: { conv: RoomConv; you: string }) {
	const acts = useSessionActs();
	const roster = useConversationMembers(conv.key);
	const [open, setOpen] = useState(false);
	const [draft, setDraft] = useState<ArchiveDraft>({ peer: "", records: "line", lasting: "once" });
	const [shared, setShared] = useState("");
	// The account travels over a direct message, so the names worth suggesting
	// are the ones in this room that can receive one. Offering the whole roster
	// suggested people the send would refuse.
	const dmable = useRoomsState((state) => state.dirs.get(conv.dir)?.dmablePeers);
	const members = [...roster.keys()].filter((name) => name !== you && dmable?.has(name.toLowerCase()) === true);
	const canKeep = useCanKeep();
	const keeping = canKeep && draft.lasting === "kept";
	const peer = draft.peer.trim();
	const { save: hand, settling } = useFormSave(
		async () => {
			setShared("");
			const refused =
				await (keeping
					? acts.offerDurableArchive(conv.key, draft.peer, draft.records)
					: acts.shareArchiveHistory(conv.key, draft.peer, draft.records));
			if (refused === "") setShared(peer);
			return refused;
		},
		(why) => historyShareRefused(peer, why),
		open,
	);
	useChangeGroup("conversation-archive-share", {
		// A name the history already went to is nothing unsaved.
		dirty: draft.peer !== "" && peer !== shared,
		discard: () => {
			setDraft({ ...draft, peer: "" });
			hand.clear();
		},
		settling,
		reveal: () => setOpen(true),
	});
	return (
		<ArchiveCard waiting={0} open={open} onOpen={() => setOpen(true)} onClose={() => setOpen(false)}>
			<RoomHistoryForm
				members={members}
				draft={draft}
				onDraft={setDraft}
				canKeep={canKeep}
				keeping={keeping}
				hand={hand}
				shared={shared}
			/>
		</ArchiveCard>
	);
}
