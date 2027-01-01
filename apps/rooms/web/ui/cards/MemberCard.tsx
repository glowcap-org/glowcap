// Who one person is, on their own surface.
//
// A roster row has to stay short, because it is one of a column of people, so
// it says a name and a state and stops. The rest of the answer lives here: which
// directory granted that name, whether this person can be reached, and what the
// reader can do about them. The room's card answers for the room and the
// directory's card for the directory, so the three divide the page's nouns
// between them and none has to guess at another's subject.
//
// The card is the same shape whoever it describes, including the
// reader. Opening your own from the rail's foot and someone else's from a
// roster should not feel like two features, and the one fact that does differ,
// that a name is granted per directory and you may hold several, is a fact
// about names rather than about whose card this is.

import { directoryName } from "../state/rooms/directory_name.ts";
import type { DirId } from "../rust/directory_id.ts";
import { memo, Suspense, useMemo, useRef } from "react";
import { memberAway, memberCardPart, memberHereNow, memberOffline } from "../../../lib/text/conversation.ts";
import { Surface } from "../behavior/async_action.ts";
import { PresenceAvatar, type PresenceState } from "../controls/Avatar.tsx";
import { arriving, kept } from "../behavior/lazy.ts";
import { useCloseForm } from "../behavior/commitment.tsx";
import { useAppActs } from "../state/app_acts.ts";
import type { RoomMemberState } from "../../../lib/room/presence.ts";
import type { DirView } from "../state/rooms/directory.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { useConversationMembers, useRoomsState } from "../state/use_state.ts";
import { LoadingSurface } from "../controls/Loading.tsx";
import { type MemberIdentity, memberIdentity } from "../state/rooms/member_identity.ts";
import { useLast, useModalDialog } from "../behavior/modal.ts";
import { useLayer } from "../behavior/use_layer.ts";
import { ModalCard } from "../controls/ModalCard.tsx";
import { ModalHead } from "../controls/ModalHead.tsx";
import { INTRODUCTION_GROUP } from "../behavior/change_groups.ts";

/** The member card's body, which loads inside its open dialog. */
const loadMemberBody = kept(() => import("./MemberBody.tsx"));

/** Everything the card paints, gathered while the member is still on screen.
 *
 * Held whole through the close transition for the reason the directory card
 * holds its own: a member who leaves as the card closes would otherwise rewrite
 * it on the way out, and the reverse transition would play over facts that were
 * never true together. */
export interface MemberView {
	/** The roster key every act here names. */
	key: string;
	name: string;
	mark: MemberIdentity["mark"];
	said: string;
	network: MemberIdentity["network"];
	/** The bridge's own word for itself when this room is bridged, so the
	 * reader's own identity control names the service rather than a hardcoded
	 * "IRC". Null in a room with no bridge. */
	bridgeBadge: string | null;
	standing: RoomMemberState;
	you: boolean;
	/** The room this reading came from. Null when the foot opened the card, which
	 * is about the reader on the page rather than in any one room, and null for a
	 * conversation that is not a room, because neither names a room to say. */
	room: string | null;
	profileEditorRoom: { key: string; name: string } | null;
	dir: DirView | null;
	dirName: string;
	/** Every name this reader holds, when the card is their own: a name belongs
	 * to one directory, so the reader's card is the one place that has to say so
	 * rather than let a single name look like it covers the page. */
	grants: readonly { id: DirId; nick: string; where: string }[];
	reachable: boolean;
	pageStanding: string;
}

export const MemberCard = memo(function MemberCard() {
	const { layer, open, held, onExited } = useLayer("member");
	const about = layer?.about ?? null;
	// Each of these is one stable reference out of the store. Building the view
	// inside the selector instead returns a fresh object on every call, so no
	// equality check can ever match it and React re-renders until it gives up;
	// the arrays this view holds are exactly what makes that fatal here. Derive
	// outside, where a `useMemo` can hold the result still.
	const convs = useRoomsState((state) => state.convs);
	const dirs = useRoomsState((state) => state.dirs);
	const homeDirectory = useRoomsState((state) => state.homeDirectory);
	const pageStanding = useRoomsState((state) => state.standing);
	const members = useConversationMembers(about?.conv ?? null);
	const view = useMemo<MemberView | null>(() => {
		if (about === null) return null;
		const conv = about.conv === null ? null : convs.get(about.conv) ?? null;
		const dir = conv === null ? null : dirs.get(conv.dir) ?? null;
		// The reader's own card comes from the foot, which is not on a room, so
		// its directory is the one that named them: the page's own where it has,
		// and the first that granted a name otherwise. The same answer the foot
		// itself draws, so the card and the lockup that opened it agree.
		const grants = [...dirs.values()]
			.filter((held) => held.saidNick !== "")
			.map((held) => ({ id: held.id, nick: held.saidNick, where: directoryName(held.id, homeDirectory) }));
		const home = [...dirs.values()].find((held) => held.id === homeDirectory && held.saidNick !== "") ??
			[...dirs.values()].find((held) => held.saidNick !== "") ?? null;
		const on = dir ?? home;
		const standing = members.get(about.name) ?? { online: false, away: "" };
		const identity = memberIdentity(about.name, standing, conv?.type === "room" ? conv.bridge : undefined);
		const you = about.conv === null || (dir !== null && dir.saidNick !== "" && about.name === dir.saidNick);
		return {
			key: about.name,
			name: identity.name,
			mark: identity.mark,
			said: identity.said,
			network: identity.network,
			bridgeBadge: conv?.type === "room" ? conv.bridge?.badge ?? null : null,
			standing,
			you,
			profileEditorRoom: you && conv?.type === "room" && conv.membership.state === "joined" &&
					conv.membershipKind === "participant" && conv.carries?.profiles && standing.online
				? { key: conv.key, name: conv.id }
				: null,
			room: conv === null || conv.type !== "room" ? null : conv.id,
			dir: on,
			dirName: on === null ? "" : directoryName(on.id, homeDirectory),
			grants,
			reachable: on !== null && on.dmablePeers.has(about.name.toLowerCase()),
			pageStanding,
		};
	}, [about, convs, dirs, homeDirectory, members, pageStanding]);
	const shown = useLast(view);
	if (!held || shown === null) return null;
	return (
		<Surface shown={open}>
			<MemberDialog open={open} onExited={onExited} view={shown} />
		</Surface>
	);
});

/** One reading of how this person is: the shape the pip on their chip wears, and
 * the sentence the row under it says. Both come out of one branch, because a pip
 * drawing "here" over a line reading "away" is the card disagreeing with itself
 * about the only fact a reader glanced at it for.
 *
 * The reader's own standing is the page's rather than any roster's. The foot can
 * open this card with no room in sight, and stepping away is something a reader
 * does everywhere at once rather than in one room. */
function presenceOf(view: MemberView): { state: PresenceState; said: string } {
	if (view.you) {
		return view.pageStanding === ""
			? { state: "online", said: memberHereNow }
			: { state: "away", said: memberAway(view.pageStanding) };
	}
	if (!view.standing.online) return { state: "offline", said: memberOffline };
	return view.standing.away === ""
		? { state: "online", said: memberHereNow }
		: { state: "away", said: memberAway(view.standing.away) };
}

const MemberBody = arriving(loadMemberBody, (module) => module.MemberBody);

function MemberDialog(
	{ open, onExited, view }: {
		open: boolean;
		onExited: () => void;
		view: MemberView;
	},
) {
	const app = useAppActs();
	const close = useRef<HTMLButtonElement>(null);
	const dialog = useRef<HTMLDialogElement>(null);
	const requestClose = useCloseForm(INTRODUCTION_GROUP, () => app.closeLayer("member"));
	useModalDialog(dialog, requestClose, close, open, onExited);
	const presence = presenceOf(view);
	return (
		<dialog ref={dialog} className="modal" aria-labelledby="membercardTitle">
			<ModalCard className="membercard">
				<div className="modal-body">
					<ModalHead
						titleId="membercardTitle"
						mark={<PresenceAvatar name={view.name} state={presence.state} />}
						title={
							<>
								<span className="membercard-name">{view.name}</span>
								{view.you && <span className="membercard-you">(you)</span>}
								{view.mark !== null && (
									<span className="chip bridge-chip" data-network={view.network}>{view.mark}</span>
								)}
							</>
						}
						closeId="membercardClose"
						closeRef={close}
						onClose={requestClose}
					/>

					<ErrorBoundary part={memberCardPart}>
						<Suspense fallback={<LoadingSurface what={memberCardPart} layout="pane" />}>
							<MemberBody view={view} presence={presence.said} />
						</Suspense>
					</ErrorBoundary>
				</div>
			</ModalCard>
		</dialog>
	);
}
