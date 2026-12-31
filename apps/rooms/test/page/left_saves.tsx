// The forms a reader can leave while their own save still runs, each behind a
// card that closes and opens again as the shipped one does.
import { type ReactNode, useState } from "react";
import { MemoryRouter, useLocation } from "react-router";
import { RoomCapabilities } from "../../web/ui/cards/RoomCapabilities.tsx";
import { RoomRecovery } from "../../web/ui/cards/RoomRecovery.tsx";
import {
	CommitmentPrompt,
	CommitmentProvider,
	GoesWithPage,
	useChangeGroup,
	useCommitments,
} from "../../web/ui/behavior/commitment.tsx";
import { RoomsBrowserProvider, useRoomsBrowser } from "../../web/ui/controller/browser.ts";
import { RoomsSessionProvider } from "../../web/ui/controller/session.ts";
import type { RoomConv } from "../../web/ui/rooms/conversation.ts";
import type { ManagedAccess } from "../../web/ui/session/managed/access/access.ts";
import type { GrantView, ManagementView } from "../../web/ui/session/managed/access/access_powers.ts";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { CapabilitySetForm } from "../../web/ui/settings/CapabilitySet.tsx";
import { CapabilitySetProvider } from "../../web/ui/settings/CapabilitySetModel.tsx";
import { HistorySettings } from "../../web/ui/settings/History.tsx";
import { SessionAccessModal } from "../../web/ui/settings/SessionAccess.tsx";
import { SessionGrantEditModal } from "../../web/ui/settings/SessionGrantEdit.tsx";
import { SessionMoves } from "../../web/ui/settings/SessionMoves.tsx";
import { UnsavedForms } from "../../web/ui/behavior/unsaved_forms.ts";
import { fakeHandle } from "../support/managed_link.ts";
import { LEFT_LINK, UNANSWERED } from "./left_saves.ts";
import type { RoomsManagedControl } from "../../../../zig-out/wasm/rooms/rooms_browser.js";

export type LeftSave = "manager" | "recovery" | "links" | "peer" | "hold" | "attach" | "access";
/** A bridged room's card over an Operations page: the one its link leads to, or
 * another. */
export type BridgedOver = "/ops/irc" | "/ops/operator";

const handle = fakeHandle<RoomsManagedControl>({});
const configured = { permissions: [] };
const grant = { label: "laptop", status: "active", effectiveStatus: "active", configured } as unknown as GrantView;
const powers = {
	available: true,
	status: "active",
	revision: "1",
	editCeiling: { permissions: [] },
} as unknown as ManagementView;

/** A card with a Close that asks what stands on it, as the page's own does. */
function Card({ children }: { children: ReactNode }) {
	const commitments = useCommitments();
	const [open, setOpen] = useState(false);
	return open
		? (
			<div id="leftCard">
				<button type="button" id="leftClose" onClick={() => commitments.request(() => setOpen(false))}>
					Close
				</button>
				{children}
			</div>
		)
		: <button type="button" id="leftOpen" onClick={() => setOpen(true)}>Open</button>;
}

/** A page with a half-typed field, and a room's card open over it. */
function Bridged({ room }: { room: RoomConv }) {
	return (
		<>
			<output id="bridgedAt">{useLocation().pathname}</output>
			<GoesWithPage value>
				<PageField />
			</GoesWithPage>
			<RoomCapabilities conv={{ ...room, managerToken: undefined }} available authoritySource="bridge" />
		</>
	);
}

function PageField() {
	const [typed, setTyped] = useState("");
	useChangeGroup(null, { dirty: typed !== "", discard: () => setTyped("") });
	return <input id="bridgedField" value={typed} onChange={(event) => setTyped(event.target.value)} />;
}

function Access() {
	const [open, setOpen] = useState(false);
	return (
		<>
			<button type="button" id="leftOpen" onClick={() => setOpen(true)}>Open</button>
			<SessionGrantEditModal
				control={{ id: "held", state: { kind: "reached", handle, grant, powers }, storage: { kind: "saved" } }}
				open={open}
				onClose={() => setOpen(false)}
			/>
		</>
	);
}

export function LeftSaves({ shown, room, ask }: {
	shown: LeftSave | BridgedOver;
	room: RoomConv;
	/** Starts a save the proof settles later. */
	ask: () => Promise<void>;
}) {
	const [forms] = useState(() => new UnsavedForms());
	const outer = useRoomsBrowser();
	const answered = () => ask().then(() => "", (error: Error) => error.message);
	/** The operations links the session keeps, and who hears that they moved. */
	const [kept] = useState(() => ({ bundle: "", changed: () => {} }));
	const [session] = useState(() =>
		fakeHandle<Parameters<typeof RoomsSessionProvider>[0]["value"]>({
			managerRoom: answered,
			recoverRoom: answered,
			takeArchivePeer: answered,
			readOpsBundle: () => Promise.resolve(kept.bundle),
			watchOpsBundle: (changed) => {
				kept.changed = changed;
				return () => {};
			},
			// A refused set comes back with the one that stands.
			replaceOpsBundle: () =>
				ask().then(
					() => ({ bundle: "", failures: [] }),
					(error: Error) => ({ bundle: "", failures: [{ capability: null, reason: error.message }] }),
				),
		})
	);
	const [browser] = useState(() =>
		fakeHandle<Parameters<typeof RoomsBrowserProvider>[0]["value"]>({
			toast: outer.toast,
			attachRoomsSession: answered,
			closeLayer: () => setClosed((was) => was + 1),
			controllerSelection: fakeHandle<typeof outer.controllerSelection>({
				getSnapshot: () => ({ kind: "attached", sturdyref: LEFT_LINK }),
			}),
		})
	);
	const [managed] = useState(() =>
		fakeHandle<ManagedRoomsSession>({
			permits: () => true,
			current: null,
			subscribe: () => () => {},
			management: fakeHandle<ManagedAccess>({
				held: [],
				issue: null,
				subscribe: () => () => {},
				getVersion: () => 0,
				moves: () => 0,
				removal: () => null,
				answerAlone: () => ask().then(() => null, (error: Error) => error.message),
				answer: (_control, press) =>
					press().then(() => null, (error: Error) => ({ said: error.message, error, moves: 0 })),
				prepare: () => Promise.resolve(),
				// The session refuses the change rather than failing to take it.
				submit: () =>
					ask().then(
						() => ({
							phase: "ended",
							intent: { kind: "label", label: "" },
							outcome: "committed",
							reason: "",
						}),
						(error: Error) =>
							error.message === UNANSWERED
								? {
									phase: "uncertain",
									intent: { kind: "label", label: "" },
									base: "1",
									request: fakeHandle({}),
									reason: error.message,
								}
								: {
									phase: "ended",
									intent: { kind: "label", label: "" },
									outcome: "refused",
									reason: error.message,
								},
					),
			}),
		})
	);
	/** How many times the room's card was put away. */
	const [closed, setClosed] = useState(0);
	const saves: Record<LeftSave | BridgedOver, () => ReactNode> = {
		"/ops/irc": () => <Bridged room={room} />,
		"/ops/operator": () => <Bridged room={room} />,
		manager: () => (
			<Card>
				<RoomCapabilities conv={room} available authoritySource="local" />
			</Card>
		),
		recovery: () => (
			<Card>
				<RoomRecovery
					conv={{ ...room, held: true, membership: { state: "unavailable", issue: "" } }}
					blocked={false}
				/>
			</Card>
		),
		links: () => (
			<CapabilitySetProvider>
				<button
					type="button"
					id="leftElsewhere"
					onClick={() => {
						kept.bundle = `ROOMS-ADMIN-PEERING ${LEFT_LINK}`;
						kept.changed();
					}}
				>
					Another tab
				</button>
				<Card>
					<CapabilitySetForm />
				</Card>
			</CapabilitySetProvider>
		),
		peer: () => (
			<HistorySettings
				canConfigure
				canRead
				keepHistory
				archiveTarget={{ kind: "owned", status: "connected", error: "" }}
			/>
		),
		hold: () => <SessionAccessModal open onClose={() => {}} />,
		attach: () => <SessionMoves attached />,
		access: () => <Access />,
	};
	return (
		<MemoryRouter initialEntries={[shown]}>
			<RoomsSessionProvider value={session}>
				<RoomsBrowserProvider value={browser}>
					<ManagedSessionProvider value={managed}>
						<CommitmentProvider unsavedForms={forms}>
							<div id="left" data-closed={closed}>{saves[shown]()}</div>
							<CommitmentPrompt />
						</CommitmentProvider>
					</ManagedSessionProvider>
				</RoomsBrowserProvider>
			</RoomsSessionProvider>
		</MemoryRouter>
	);
}
