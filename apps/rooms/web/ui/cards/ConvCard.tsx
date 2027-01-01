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

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import { memo, Suspense, useEffect, useEffectEvent, useRef, useState } from "react";
import { homeDirectoryName } from "../../../lib/text/directory.ts";
import { awayOf, awayWords, type SessionConv } from "../state/chat/conversation.ts";
import { dirMarkIn, type DirView } from "../state/rooms/directory.ts";
import { useRoomsState } from "../state/use_state.ts";
import { activeConvOf } from "../state/store.ts";
import { peerHere } from "../state/chat/writing.ts";
import { useAppActs } from "../state/app_acts.ts";
import { Surface } from "../behavior/async_action.ts";
import { useLast, useModalDialog } from "../behavior/modal.ts";
import type { LayerOf } from "../state/view/layers.ts";
import { useLayer } from "../behavior/use_layer.ts";
import { ModalHead } from "../controls/ModalHead.tsx";
import { roomMarkGlyph, roomMarkTitle } from "../rooms/room_mark.tsx";
import { roomPreset } from "../../../lib/room/policy.ts";
import { DirectAvatar } from "../controls/Avatar.tsx";
import { convCalled } from "../content/text.ts";
import { GoesWithPage, useCommitments } from "../behavior/commitment.tsx";
import { convBodyPart } from "../../../lib/text/conversation.ts";
import { arriving, kept, prefetch } from "../behavior/lazy.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";
import { ModalCard } from "../controls/ModalCard.tsx";

const loadConvBody = kept(() => import("./ConvBody.tsx"));
const ConvBody = arriving(loadConvBody, (module) => module.ConvBody);

export const ConvCard = memo(function ConvCard() {
	const { layer, open, retain, held, onExited } = useLayer("conversation");
	const onScreen = useRoomsState(activeConvOf);
	const conv = onScreen?.type === "directory" ? null : onScreen;
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const dir = useRoomsState((state) => conv === null ? null : state.dirs.get(conv.dir) ?? null);
	const mark = useRoomsState((state) =>
		conv === null ? undefined : dirMarkIn(conv.dir, state.homeDirectory, state.dirs)
	);
	const online = useRoomsState((state) => conv?.type === "dm" && peerHere(state, conv));
	// The card leaves the way it stood, so what it showed is kept until it is gone.
	const shown = useLast(layer === null || conv === null ? null : { layer, conv, dir, homeDirectory, mark, online });
	const away = useRoomsState((state) =>
		shown?.conv.type === "dm" ? awayOf(awayWords(state.convs, state.members), shown.conv.dir, shown.conv.id) : null
	);
	// Asked for with the page, so the first card that opens finds its body.
	useEffect(() => prefetch(loadConvBody), []);
	if (!held || shown === null) return null;
	return (
		<Surface shown={open}>
			<ConvDialog
				open={open}
				retain={retain}
				onExited={onExited}
				{...shown}
				away={away}
			/>
		</Surface>
	);
});

/** The same mark the title, the rail, and the log wear: a public room is its
 * hash, a private one a lock, a person their chip. */
function ConvMark(
	{ conv, online, away }: { conv: SessionConv; online: boolean; away: string | null },
) {
	if (conv.type === "dm") return <DirectAvatar conv={conv} online={online} away={away} />;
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
		dir,
		homeDirectory,
		mark,
		online,
		away,
		layer,
	}: {
		dir: DirView | null;
		homeDirectory: DirId | null;
		mark: string | undefined;
		online: boolean;
		layer: LayerOf<"conversation">;
		open: boolean;
		retain: boolean;
		onExited: () => void;
		conv: SessionConv;
		away: string | null;
	},
) {
	const app = useAppActs();
	const commitments = useCommitments();
	const close = useRef<HTMLButtonElement>(null);
	const dialog = useRef<HTMLDialogElement>(null);
	// The conversation asked about leaving, because the browser's Back can put
	// another one on the card.
	const [askedOf, setAskedOf] = useState(layer.leaving ? conv.key : null);
	const setAsking = (asked: boolean) => setAskedOf(asked ? conv.key : null);
	// Each request to open the card says whether it asks. Staying answers it, so
	// a card that comes back from behind another does not ask again.
	const opened = useEffectEvent((leaving: boolean) => setAsking(leaving));
	useEffect(() => opened(layer.leaving), [layer]);
	const requestClose = () => commitments.request(() => app.closeLayer("conversation"));
	useModalDialog(dialog, requestClose, close, open, onExited, retain);
	const directory = dir === null ? homeDirectoryName : directoryName(dir.id, homeDirectory);
	const named = convCalled(conv);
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
					<GoesWithPage value>
						<ErrorBoundary part={convBodyPart} over={conv.key}>
							<Suspense fallback={<LoadingSurface what={convBodyPart} layout="pane" />}>
								<ConvBody
									conv={conv}
									dir={dir}
									directory={directory}
									named={named}
									asking={askedOf === conv.key}
									setAsking={setAsking}
									initialPane={layer.pane}
									request={layer.request}
								/>
							</Suspense>
						</ErrorBoundary>
					</GoesWithPage>
				</div>
			</ModalCard>
		</dialog>
	);
}
