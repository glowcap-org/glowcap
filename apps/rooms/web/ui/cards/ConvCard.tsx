// What is known about the conversation on screen, on its own surface.
//
// The title is the way in: a name is something you can ask about, and this is
// the answer. `/details` opens the same card. It is not the directory's card,
// that one stays the rail caption's, and it is not Operations. It is the
// facts this tab already holds about this room or this line: how it is
// reached, where the session stands, and the rest a reader would open the
// name to check. The directory's name is the door to that card, the way the
// rail caption is. Standing and leave live here too, because a name you can
// ask about is also a name you can stand in and a name you can give back.
// The title's close mark asks to leave here, the same question this card
// already asked. `/invite` and `/join` stay commands: they are destinations and offers, not
// facts about this conversation.

import { lazy, memo, Suspense, useEffect, useLayoutEffect, useRef, useState } from "react";
import { homeDirectoryName } from "../../../lib/text/directory.ts";
import type { AdministeredBridge } from "../ops/capabilities.ts";
import { awayOf, awayWords, type SessionConv } from "../conversation.ts";
import type { DirId, DirView } from "../directory.ts";
import { useRoomsState } from "../hooks.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useHeldModal, useModalDialog } from "../modal.ts";
import { ModalHead } from "../ModalHead.tsx";
import { roomMarkGlyph, roomMarkTitle } from "../room_mark.tsx";
import { roomPreset } from "../room_policy.ts";
import { Avatar, PresenceAvatar, presenceState } from "../Avatar.tsx";
import { directoryName, roomCalled } from "../text.ts";
import type { ArchiveShareView } from "../archive_model.ts";
import { useCommitments } from "../commitment.tsx";
import { convBodyPart } from "../../../lib/text/conversation.ts";
import { loadConvBody, prefetch } from "../chunks.ts";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { LoadingSurface } from "../Loading.tsx";
import { ModalCard } from "../ModalCard.tsx";

const ConvBody = lazy(loadConvBody);

export const ConvCard = memo(function ConvCard(
	{
		canInteract,
		conv,
		archiveShares,
		dir,
		homeDirectory,
		mark,
		standing,
		follows,
		online,
		open,
		initialPane,
		request,
		administeredBridge,
		retain = false,
		askingLeave,
		onLayer,
	}: {
		canInteract: boolean;
		conv: SessionConv | null;
		archiveShares: readonly ArchiveShareView[];
		dir: DirView | null;
		homeDirectory: DirId | null;
		mark: string | undefined;
		standing: string;
		follows: string;
		online: boolean;
		open: boolean;
		initialPane: "about" | "bridge" | "capabilities";
		request: number;
		administeredBridge: AdministeredBridge | null;
		retain?: boolean;
		askingLeave: boolean;
		onLayer: (held: boolean) => void;
	},
) {
	type View = {
		conv: SessionConv;
		archiveShares: readonly ArchiveShareView[];
		dir: DirView | null;
		homeDirectory: DirId | null;
		mark: string | undefined;
		standing: string;
		follows: string;
		online: boolean;
		initialPane: "about" | "bridge" | "capabilities";
		request: number;
		administeredBridge: AdministeredBridge | null;
		canInteract: boolean;
	};
	const last = useRef<View | null>(
		conv === null ? null : {
			conv,
			archiveShares,
			dir,
			homeDirectory,
			mark,
			standing,
			follows,
			online,
			initialPane,
			request,
			administeredBridge,
			canInteract,
		},
	);
	if (conv !== null) {
		last.current = {
			conv,
			archiveShares,
			dir,
			homeDirectory,
			mark,
			standing,
			follows,
			online,
			initialPane,
			request,
			administeredBridge,
			canInteract,
		};
	}
	const shown = last.current;
	const away = useRoomsState((state) =>
		shown?.conv.type === "dm" ? awayOf(awayWords(state.convs, state.members), shown.conv.dir, shown.conv.id) : null
	);
	// The body is fetched ahead so the first open finds it.
	useEffect(() => prefetch(loadConvBody), []);
	const { held, onExited } = useHeldModal(open, retain);
	useLayoutEffect(() => {
		onLayer(held);
		return () => onLayer(false);
	}, [held, onLayer]);
	if (!held || shown === null) return null;
	return (
		<ConvDialog
			open={open}
			retain={retain}
			onExited={onExited}
			{...shown}
			away={away}
			askingLeave={askingLeave}
		/>
	);
});

/** The same mark the title, the rail, and the log wear: a public room is its
 * hash, a private one a lock, a person their chip. */
function ConvMark(
	{ conv, online, away }: { conv: SessionConv; online: boolean; away: string | null },
) {
	if (conv.type === "dm") {
		if (conv.line === "closed") return <Avatar name={conv.id} />;
		return (
			<PresenceAvatar
				name={conv.id}
				state={presenceState(online, away)}
				reason={away ?? undefined}
			/>
		);
	}
	return (
		<span
			className={conv.held ? "hash held-lock" : "hash"}
			aria-hidden="true"
			title={roomMarkTitle(roomPreset(conv.policy))}
		>
			{roomMarkGlyph(roomPreset(conv.policy), 14)}
		</span>
	);
}

function ConvDialog(
	{
		open,
		retain,
		onExited,
		conv,
		archiveShares,
		dir,
		homeDirectory,
		mark,
		standing,
		follows,
		online,
		away,
		initialPane,
		request,
		administeredBridge,
		canInteract,
		askingLeave,
	}: {
		open: boolean;
		retain: boolean;
		onExited: () => void;
		conv: SessionConv;
		archiveShares: readonly ArchiveShareView[];
		dir: DirView | null;
		homeDirectory: DirId | null;
		mark: string | undefined;
		standing: string;
		follows: string;
		online: boolean;
		away: string | null;
		initialPane: "about" | "bridge" | "capabilities";
		request: number;
		administeredBridge: AdministeredBridge | null;
		canInteract: boolean;
		askingLeave: boolean;
	},
) {
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const close = useRef<HTMLButtonElement>(null);
	const dialog = useRef<HTMLDialogElement>(null);
	const [asking, setAsking] = useState(askingLeave);
	useEffect(() => {
		if (askingLeave) setAsking(true);
		else if (open) setAsking(false);
	}, [askingLeave, open]);
	const requestClose = () => commitments.request(() => browser.closeAboutConversation());
	useModalDialog(dialog, requestClose, close, open, onExited, retain);
	const directory = dir === null ? homeDirectoryName : directoryName(dir.id, homeDirectory);
	const named = conv.type === "room" ? roomCalled(conv.id, conv.held) : conv.id;
	return (
		<dialog ref={dialog} className="modal" aria-labelledby="convcardTitle">
			{
				/* The card wears the directory's mark the way the topbar stripe
				    does: arriving from a coloured conversation to find nothing
				    coloured makes a reader check they opened the right one. */
			}
			<ModalCard className="conversation-card" data-dir={mark}>
				<div className="modal-body">
					<ModalHead
						titleId="convcardTitle"
						mark={<ConvMark conv={conv} online={online} away={away} />}
						title={conv.id}
						closeId="convcardClose"
						closeRef={close}
						onClose={requestClose}
					/>
					<ErrorBoundary part={convBodyPart}>
						<Suspense fallback={<LoadingSurface what={convBodyPart} layout="pane" />}>
							<ConvBody
								conv={conv}
								archiveShares={archiveShares}
								dir={dir}
								directory={directory}
								named={named}
								standing={standing}
								follows={follows}
								asking={asking}
								setAsking={setAsking}
								askingLeave={askingLeave}
								initialPane={initialPane}
								request={request}
								administeredBridge={administeredBridge}
								canInteract={canInteract}
							/>
						</Suspense>
					</ErrorBoundary>
				</div>
			</ModalCard>
		</dialog>
	);
}
