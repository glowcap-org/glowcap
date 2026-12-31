// A room's card for the notices proof: its real tabs, with a Close that asks
// the forms on it first, as the page's own does.
import type { DirId } from "../../web/ui/rust/directory_id.ts";
import { type RefObject, useEffect, useEffectEvent, useRef, useState } from "react";
import { MemoryRouter } from "react-router";
import { ConvBody } from "../../web/ui/cards/ConvBody.tsx";
import { CommitmentPrompt, CommitmentProvider, useCommitments } from "../../web/ui/behavior/commitment.tsx";
import { CapabilitySetForm } from "../../web/ui/settings/CapabilitySet.tsx";
import { CapabilitySetProvider, useCapabilitySetModel } from "../../web/ui/settings/CapabilitySetModel.tsx";
import { type Conv, type DmConv, type RoomConv, roomSeat } from "../../web/ui/state/chat/conversation.ts";
import { useRoomsState } from "../../web/ui/state/use_state.ts";
import { WritingProvider } from "../../web/ui/chat/writing.tsx";
import { SessionProvider } from "../../web/ui/session/context.tsx";
import { SurfaceScope } from "../../web/ui/controls/Menu.tsx";
import { useDirectAttempt } from "../../web/ui/chat/composer/direct_attempt.ts";
import { useComposerReconnect } from "../../web/ui/chat/composer/ComposerReconnect.tsx";
import type { RoomsSession } from "../../web/ui/session/session.ts";
import * as state from "../../web/ui/state/all.ts";
import type { RoomsStore } from "../../web/ui/state/store.ts";
import { UnsavedForms } from "../../web/ui/state/view/unsaved_forms.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { fakeHandle } from "../support/attached_link.ts";

const session = fakeHandle<RoomsSession>({
	permits: () => true,
	current: null,
	subscribe: () => () => {},
});

/** The operations links on their Settings tab, whose save runs on when the tab
 * is left. */
export function LinksCard() {
	const [forms] = useState(() => new UnsavedForms());
	return (
		<CommitmentProvider unsavedForms={forms}>
			<CapabilitySetProvider>
				<LinksTab />
			</CapabilitySetProvider>
		</CommitmentProvider>
	);
}

function LinksTab() {
	const links = useCapabilitySetModel();
	const commitments = useCommitments();
	const [shown, setShown] = useState(true);
	const [open, setOpen] = useState(true);
	if (!open) return <p id="linksClosed">closed</p>;
	return (
		<div id="links">
			<button type="button" id="linksSave" onClick={() => void links.commit(new Map())}>Save</button>
			<button type="button" id="linksLeave" onClick={() => setShown(false)}>Leave</button>
			<button type="button" id="linksClose" onClick={() => commitments.request(() => setOpen(false))}>
				Close
			</button>
			{shown && <CapabilitySetForm />}
		</div>
	);
}

/** A member's own bridge identity on a room's card, while their seat ends and
 * another begins. */
export function SeatedCard({ store, directory }: { store: RoomsStore; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	const [key] = useState(() => {
		state.patchDir(store, directory, { nick: "ada" });
		return state.ensureRoom(store, directory, "bridged", { persistId: "bridged", policy: OPEN_ROOM_POLICY })
			.key;
	});
	const reseat = (seat: string) => {
		state.setRoomMembership(store, key, { state: "joined", seat: { key: seat, watching: false } });
		const held = { network: "libera", state: "rooms", nick: "ada", badge: "IRC", said: "" } as const;
		const here = new Map([["ada", { online: true, away: "", seat: held }]]);
		store.set({ members: new Map(store.get().members).set(key, here) });
	};
	const seat = useEffectEvent(reseat);
	useEffect(() => seat("one"), []);
	const conv = useRoomsState((state) => state.convs.get(key)) as RoomConv | undefined;
	const dir = useRoomsState((state) => state.dirs.get(directory));
	const seated = useRef(false);
	const [open, setOpen] = useState(true);
	if (!open) return <p id="seatedClosed">closed</p>;
	if (conv == null || roomSeat(conv) == null && !seated.current) return null;
	seated.current = true;
	return (
		<MemoryRouter>
			<SessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<div id="seated">
						<SeatedClose onClose={() => setOpen(false)} />
						<button
							type="button"
							id="seatEnd"
							onClick={() =>
								state.setRoomMembership(store, key, { state: "unavailable", issue: "ended" })}
						>
							End
						</button>
						<button type="button" id="seatNext" onClick={() => reseat(crypto.randomUUID())}>Next</button>
						<ConvBody
							conv={conv!}
							dir={dir ?? null}
							directory="directory"
							named="#bridged"
							asking={false}
							setAsking={() => {}}
							initialPane="bridge"
							request={0}
						/>
					</div>
					<CommitmentPrompt />
				</CommitmentProvider>
			</SessionProvider>
		</MemoryRouter>
	);
}

/** Closes as the page's own card does, asking what stands on it first. */
function SeatedClose({ onClose }: { onClose: () => void }) {
	const commitments = useCommitments();
	return <button type="button" id="seatedClose" onClick={() => commitments.request(onClose)}>Close</button>;
}

/** A direct message's card that moves to another while it stays open, as the
 * browser's Back does. */
export function DirectCard({ store, directory, peers }: {
	store: RoomsStore;
	directory: DirId;
	peers: readonly [DmConv, DmConv];
}) {
	const [forms] = useState(() => new UnsavedForms());
	const [at, setAt] = useState<0 | 1>(0);
	return (
		<SessionProvider value={session}>
			<CommitmentProvider unsavedForms={forms}>
				<div id="directCard">
					<button type="button" id="directNext" onClick={() => setAt(1)}>Next</button>
					<ConvBody
						conv={peers[at]}
						dir={store.get().dirs.get(directory) ?? null}
						directory="directory"
						named={peers[at].id}
						asking={false}
						setAsking={() => {}}
						initialPane="about"
						request={0}
					/>
				</div>
			</CommitmentProvider>
		</SessionProvider>
	);
}

/** The composer's ways back into a room and a direct conversation, behind the
 * phone's list of rooms, in front of it, or once the reader is on another
 * conversation, which the same composer serves. */
export function Rejoin({ store, directory, direct, at }: {
	store: RoomsStore;
	directory: DirId;
	direct: DmConv;
	at: "shown" | "hidden" | "moved";
}) {
	const field = useRef<HTMLTextAreaElement>(null);
	const [conv] = useState(() => {
		const annex = state.ensureRoom(store, directory, "annex", {
			persistId: "annex",
			policy: OPEN_ROOM_POLICY,
		});
		const room: RoomConv = { ...annex, membership: { state: "unavailable", issue: "" } };
		state.put(store, room);
		return room;
	});
	return (
		<SurfaceScope hidden={at === "hidden"} returnTo="act">
			<WritingProvider conv={at === "moved" ? direct : conv}>
				<RejoinPress conv={at === "moved" ? direct : conv} field={field} />
			</WritingProvider>
			<ReconnectPress store={store} direct={direct} moved={at === "moved"} />
			<textarea ref={field} />
		</SurfaceScope>
	);
}

function RejoinPress({ conv, field }: { conv: Conv; field: RefObject<HTMLTextAreaElement | null> }) {
	const { press, why } = useComposerReconnect(conv, field);
	return (
		<div id="rejoin">
			{press}
			<p>{why}</p>
		</div>
	);
}

function ReconnectPress(
	{ store, direct, moved }: { store: RoomsStore; direct: DmConv; moved: boolean },
) {
	useEffect(() => state.put(store, { ...direct, line: { state: "closed" } }), [store, direct]);
	const conv = useRoomsState((state) => state.convs.get(direct.key));
	const { reconnect, why } = useDirectAttempt(moved ? null : conv ?? null);
	return (
		<div id="reconnect">
			<button type="button" onClick={reconnect}>Reconnect</button>
			<p>{why}</p>
		</div>
	);
}

export function RoomCard({ store, directory }: { store: RoomsStore; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	return (
		<MemoryRouter>
			<SessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<Card store={store} directory={directory} />
					<CommitmentPrompt />
				</CommitmentProvider>
			</SessionProvider>
		</MemoryRouter>
	);
}

/** A room this page manages. */
export function managedRoom(store: RoomsStore, directory: DirId): RoomConv {
	return {
		...state.ensureRoom(store, directory, "atrium", { persistId: "atrium", policy: OPEN_ROOM_POLICY }),
		membership: { state: "joined" },
		managerToken: "manager-token",
		grants: new Set(["steward"]),
	};
}

function Card({ store, directory }: { store: RoomsStore; directory: DirId }) {
	const commitments = useCommitments();
	const [asking, setAsking] = useState(false);
	const [open, setOpen] = useState(true);
	const [conv] = useState(() => managedRoom(store, directory));
	if (!open) return <p id="cardClosed">closed</p>;
	return (
		<div id="card">
			<button type="button" id="cardClose" onClick={() => commitments.request(() => setOpen(false))}>
				Close
			</button>
			<ConvBody
				conv={conv}
				dir={store.get().dirs.get(directory) ?? null}
				directory="directory"
				named="#atrium"
				asking={asking}
				setAsking={setAsking}
				initialPane="capabilities"
				request={0}
			/>
		</div>
	);
}
