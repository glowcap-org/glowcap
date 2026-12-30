// A room's card for the notices proof: its real tabs, with a Close that asks
// the forms on it first, as the page's own does.
import { type RefObject, useEffect, useRef, useState } from "react";
import { MemoryRouter } from "react-router";
import { ConvBody } from "../../web/ui/cards/ConvBody.tsx";
import { CommitmentPrompt, CommitmentProvider, useCommitments } from "../../web/ui/commitment.tsx";
import { CapabilitySetForm } from "../../web/ui/settings/CapabilitySet.tsx";
import { CapabilitySetProvider, useCapabilitySetModel } from "../../web/ui/settings/CapabilitySetModel.tsx";
import { type Conv, type DmConv, type RoomConv, roomSeat } from "../../web/ui/conversation.ts";
import type { DirId } from "../../web/ui/directory.ts";
import { useRoomsState } from "../../web/ui/hooks.ts";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import { SurfaceScope } from "../../web/ui/Menu.tsx";
import { useDirectAttempt } from "../../web/ui/panes/direct_attempt.ts";
import { useComposerReconnect } from "../../web/ui/panes/ComposerReconnect.tsx";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import * as store from "../../web/ui/store.ts";
import type { PageProjection } from "../../web/ui/store/projection.ts";
import { UnsavedForms } from "../../web/ui/unsaved_forms.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { fakeHandle } from "../support/managed_link.ts";

const managed = fakeHandle<ManagedRoomsSession>({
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
export function SeatedCard({ projection, directory }: { projection: PageProjection; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	const [key] = useState(() => {
		store.patchDir(projection, directory, { nick: "ada" });
		return store.ensureRoom(projection, directory, "bridged", { persistId: "bridged", policy: OPEN_ROOM_POLICY })
			.key;
	});
	const reseat = (seat: string) => {
		store.setRoomMembership(projection, key, { state: "joined", seat: { key: seat, watching: false } });
		const held = { network: "libera", state: "rooms", nick: "ada", badge: "IRC", said: "" } as const;
		const here = new Map([["ada", { online: true, away: "", seat: held }]]);
		projection.set({ members: new Map(projection.get().members).set(key, here) });
	};
	useEffect(() => reseat("one"), []);
	const conv = useRoomsState((state) => state.convs.get(key)) as RoomConv | undefined;
	const dir = useRoomsState((state) => state.dirs.get(directory));
	const seated = useRef(false);
	const [open, setOpen] = useState(true);
	if (!open) return <p id="seatedClosed">closed</p>;
	if (conv == null || roomSeat(conv) == null && !seated.current) return null;
	seated.current = true;
	return (
		<MemoryRouter>
			<ManagedSessionProvider value={managed}>
				<CommitmentProvider unsavedForms={forms}>
					<div id="seated">
						<SeatedClose onClose={() => setOpen(false)} />
						<button
							type="button"
							id="seatEnd"
							onClick={() =>
								store.setRoomMembership(projection, key, { state: "unavailable", issue: "ended" })}
						>
							End
						</button>
						<button type="button" id="seatNext" onClick={() => reseat(crypto.randomUUID())}>Next</button>
						<ConvBody
							conv={conv!}
							archiveShares={[]}
							dir={dir ?? null}
							directory="directory"
							named="#bridged"
							standing=""
							follows="you"
							asking={false}
							setAsking={() => {}}
							initialPane="bridge"
							request={0}
							administeredBridge={null}
							canInteract
						/>
					</div>
					<CommitmentPrompt />
				</CommitmentProvider>
			</ManagedSessionProvider>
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
export function DirectCard({ projection, directory, peers }: {
	projection: PageProjection;
	directory: DirId;
	peers: readonly [DmConv, DmConv];
}) {
	const [forms] = useState(() => new UnsavedForms());
	const [at, setAt] = useState<0 | 1>(0);
	return (
		<ManagedSessionProvider value={managed}>
			<CommitmentProvider unsavedForms={forms}>
				<div id="directCard">
					<button type="button" id="directNext" onClick={() => setAt(1)}>Next</button>
					<ConvBody
						conv={peers[at]}
						archiveShares={[]}
						dir={projection.get().dirs.get(directory) ?? null}
						directory="directory"
						named={peers[at].id}
						standing=""
						follows="you"
						asking={false}
						setAsking={() => {}}
						initialPane="about"
						request={0}
						administeredBridge={null}
						canInteract
					/>
				</div>
			</CommitmentProvider>
		</ManagedSessionProvider>
	);
}

/** The composer's ways back into a room and a direct conversation, behind the
 * phone's list of rooms, in front of it, or once the reader is on another
 * conversation, which the same composer serves. */
export function Rejoin({ projection, directory, direct, at }: {
	projection: PageProjection;
	directory: DirId;
	direct: DmConv;
	at: "shown" | "hidden" | "moved";
}) {
	const field = useRef<HTMLTextAreaElement>(null);
	const [conv] = useState(() => {
		const annex = store.ensureRoom(projection, directory, "annex", {
			persistId: "annex",
			policy: OPEN_ROOM_POLICY,
		});
		const room: RoomConv = { ...annex, membership: { state: "unavailable", issue: "" } };
		store.put(projection, room);
		return room;
	});
	return (
		<SurfaceScope hidden={at === "hidden"} returnTo="act">
			<RejoinPress conv={at === "moved" ? direct : conv} field={field} />
			<ReconnectPress projection={projection} direct={direct} moved={at === "moved"} />
			<textarea ref={field} />
		</SurfaceScope>
	);
}

function RejoinPress({ conv, field }: { conv: Conv; field: RefObject<HTMLTextAreaElement | null> }) {
	const { press, why } = useComposerReconnect(conv, true, field);
	return (
		<div id="rejoin">
			{press}
			<p>{why}</p>
		</div>
	);
}

function ReconnectPress(
	{ projection, direct, moved }: { projection: PageProjection; direct: DmConv; moved: boolean },
) {
	useEffect(() => store.put(projection, { ...direct, line: { state: "closed" } }), []);
	const conv = useRoomsState((state) => state.convs.get(direct.key));
	const { reconnect, why } = useDirectAttempt(moved ? null : conv ?? null);
	return (
		<div id="reconnect">
			<button type="button" onClick={reconnect}>Reconnect</button>
			<p>{why}</p>
		</div>
	);
}

export function RoomCard({ projection, directory }: { projection: PageProjection; directory: DirId }) {
	const [forms] = useState(() => new UnsavedForms());
	return (
		<MemoryRouter>
			<ManagedSessionProvider value={managed}>
				<CommitmentProvider unsavedForms={forms}>
					<Card projection={projection} directory={directory} />
					<CommitmentPrompt />
				</CommitmentProvider>
			</ManagedSessionProvider>
		</MemoryRouter>
	);
}

/** A room this page manages. */
export function managedRoom(projection: PageProjection, directory: DirId): RoomConv {
	return {
		...store.ensureRoom(projection, directory, "atrium", { persistId: "atrium", policy: OPEN_ROOM_POLICY }),
		membership: { state: "joined" },
		managerToken: "manager-token",
		grants: new Set(["steward"]),
	};
}

function Card({ projection, directory }: { projection: PageProjection; directory: DirId }) {
	const commitments = useCommitments();
	const [asking, setAsking] = useState(false);
	const [open, setOpen] = useState(true);
	const [conv] = useState(() => managedRoom(projection, directory));
	if (!open) return <p id="cardClosed">closed</p>;
	return (
		<div id="card">
			<button type="button" id="cardClose" onClick={() => commitments.request(() => setOpen(false))}>
				Close
			</button>
			<ConvBody
				conv={conv}
				archiveShares={[]}
				dir={projection.get().dirs.get(directory) ?? null}
				directory="directory"
				named="#atrium"
				standing=""
				follows="you"
				asking={asking}
				setAsking={setAsking}
				initialPane="capabilities"
				request={0}
				administeredBridge={null}
				canInteract
			/>
		</div>
	);
}
