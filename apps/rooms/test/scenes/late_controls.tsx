// Controls for the notices proof that change something kept elsewhere, each
// drawn by itself so its card or row can go before the answer.
import type { DirId } from "../../web/ui/rust/directory_id.ts";
import {
	type ComponentProps,
	type ReactNode,
	startTransition,
	Suspense,
	use,
	useLayoutEffect,
	useMemo,
	useRef,
	useState,
} from "react";
import { MemoryRouter } from "react-router";
import type { BridgeForm } from "../../lib/bridge/form.ts";
import { OPEN_ROOM_POLICY } from "../../lib/room/policy.ts";
import { kept } from "../../web/ui/behavior/lazy.ts";
import { Surface, useAsyncAction } from "../../web/ui/behavior/async_action.ts";
import { BridgeIdentityForm } from "../../web/ui/cards/BridgeIdentityForm.tsx";
import { BridgeFormView } from "../../web/ui/cards/BridgeFormView.tsx";
import { ConvCard } from "../../web/ui/cards/ConvCard.tsx";
import { DirectoryCard } from "../../web/ui/cards/DirectoryCard.tsx";
import { MemberProfileEditor } from "../../web/ui/cards/MemberProfileEditor.tsx";
import {
	CommitmentPrompt,
	CommitmentProvider,
	useChangeGroup,
	useCommitments,
} from "../../web/ui/behavior/commitment.tsx";
import { AppActsProvider } from "../../web/ui/state/app_acts.ts";
import { SessionActsProvider } from "../../web/ui/session/acts.ts";
import type { DmConv, RoomConv } from "../../web/ui/state/chat/conversation.ts";
import type { DirView } from "../../web/ui/state/rooms/directory.ts";
import {
	operatorLinkRemove,
	operatorLinkRemoveEffect,
	operatorRevokeAsk,
	referencesRetiring,
} from "../../lib/text/operator.ts";
import { useOperatorActs } from "../../web/ui/operations/operator_acts.tsx";
import { OperatorActivityProvider } from "../../web/ui/operations/operator_activity.tsx";
import { Deployment } from "../../web/ui/operations/Deployment.tsx";
import type { RoomsOperatorState } from "../../web/ui/state/operations/capabilities.ts";
import { OperatorSweep } from "../../web/ui/operations/OperatorSweep.tsx";
import { OperatorSearch } from "../../web/ui/operations/OperatorSearch.tsx";
import { createOperatorActivity } from "../../web/ui/session/operations/operator_activity.ts";
import { PeeringPane } from "../../web/ui/operations/Peering.tsx";
import type { AccessControls } from "../../web/ui/session/access/access.ts";
import { type GrantView, type ManagementView, NO_MANAGEMENT } from "../../web/ui/session/access/access_powers.ts";
import { SessionProvider } from "../../web/ui/session/context.tsx";
import type { DescribedControl } from "../../web/ui/session/access/held_control.ts";
import type { RoomsSession } from "../../web/ui/session/session.ts";
import type { EndingListener } from "../../web/ui/session/changes/effects.ts";
import { SessionRecoveryModal } from "../../web/ui/settings/recovery/SessionRecovery.tsx";
import { SessionAccessModal } from "../../web/ui/settings/SessionAccess.tsx";
import { HistorySettings } from "../../web/ui/settings/History.tsx";
import { SessionDataModal } from "../../web/ui/settings/SessionData.tsx";
import { SessionGrantEditModal } from "../../web/ui/settings/SessionGrantEdit.tsx";
import { ShareControl } from "../../web/ui/settings/ShareControl.tsx";
import { DirectMessages } from "../../web/ui/sidebar/dms.tsx";
import { ensureRoom, put } from "../../web/ui/state/chat/convs.ts";
import { patchDir } from "../../web/ui/state/rooms/dirs.ts";
import { closeLayer, closeLayers, type Layer, openLayer } from "../../web/ui/state/view/layers.ts";
import type { RoomsStore } from "../../web/ui/state/store.ts";
import { UnsavedForms } from "../../web/ui/state/view/unsaved_forms.ts";
import deploymentReview from "../ui/operations/deployment/sample.json" with { type: "json" };
import { fakeHandle } from "../support/attached_link.ts";
import { managedRoom } from "./notices_card.tsx";
import { Choosing } from "./operator_choice.tsx";
import type { RoomsManagedControl } from "../../../../zig-out/wasm/rooms/rooms_browser.js";

export type LateControl =
	| "directory"
	| "room"
	| "direct"
	| "profile"
	| "bridge"
	| "peering"
	| "accessRow"
	| "accessCard"
	| "accessName"
	| "share"
	| "shareLink"
	| "history"
	| "archive"
	| "suspended"
	| "sessionData"
	| "operator"
	| "deployment"
	| "recovery"
	| "recoverySeveral"
	| "search"
	| "bridgeRead"
	| "sweep"
	| "question"
	| "choice";

type Browser = ComponentProps<typeof AppActsProvider>["value"];

const form: BridgeForm = {
	scope: "libera",
	title: "Your libera identity",
	said: "Rooms only.",
	fields: [],
	actions: [{ id: "link", label: "Link to IRC", busyLabel: "Linking…", tone: "primary", remembered: true }],
};

/** An access this page holds, whose powers are `powers`. */
const held = (powers: ManagementView): DescribedControl => ({
	id: "held",
	state: { kind: "reached", handle: fakeHandle({}), grant: null, powers },
	storage: { kind: "saved" },
});
const handle = fakeHandle<RoomsManagedControl>({});
const revoked = held({ available: false });
const reachable = held({ available: true });

/** An access another device can rename while its card is open. */
function NamedAccess() {
	const [name, setName] = useState("laptop");
	const configured = { permissions: [] };
	const grant = { label: name, status: "active", effectiveStatus: "active", configured } as unknown as GrantView;
	const powers = { available: true, status: "active", editCeiling: { permissions: [] } } as unknown as ManagementView;
	return (
		<>
			<button type="button" id="rename" onClick={() => setName("desk")}>Rename</button>
			<SessionGrantEditModal
				control={{ id: "held", state: { kind: "reached", handle, grant, powers }, storage: { kind: "saved" } }}
				open
				onClose={() => {}}
			/>
		</>
	);
}

const peer = { kind: "peer", status: "connected", error: "" } as const;

// The old controls stay interactive while React prepares their replacements.
function SuspendedEdit() {
	const [next, setNext] = useState(false);
	const [gate] = useState(() => {
		const ready = Promise.withResolvers<void>();
		const read = kept(() => {
			queueMicrotask(() => document.getElementById("replaceEdit")?.setAttribute("data-waiting", ""));
			return ready.promise;
		});
		return { read, resolve: ready.resolve };
	});
	const [answer, setAnswer] = useState("");
	return (
		<>
			<button type="button" id="replaceEdit" onClick={() => startTransition(() => setNext(true))}>Replace</button>
			<button type="button" id="finishEdit" onClick={() => gate.resolve()}>Finish</button>
			<Suspense fallback="Waiting">
				<Edit next={next} gate={gate.read} answer={setAnswer} />
			</Suspense>
			<output id="editAnswer">{answer}</output>
		</>
	);
}

function Edit({ next, gate, answer }: { next: boolean; gate: () => Promise<void>; answer: (result: string) => void }) {
	const commitments = useCommitments();
	useChangeGroup("edit", { dirty: next, discard: () => {} });
	const action = useAsyncAction(() => {
		answer([next ? "new" : "old", commitments.holds({ only: ["edit"] }) ? "dirty" : "clean"].join(" "));
		return Promise.resolve();
	});
	return (
		<>
			<button type="button" id="pressEdit" onClick={() => void action.run()}>{next ? "New" : "Old"}</button>
			{next && <WaitingEdit gate={gate} />}
		</>
	);
}

function WaitingEdit({ gate }: { gate: () => Promise<void> }) {
	use(gate());
	return null;
}

/** The session's data card, which its own Close puts away. */
function SessionData() {
	const [open, setOpen] = useState(true);
	return (
		<>
			<button type="button" id="dataOpen" onClick={() => setOpen(true)}>Session data</button>
			<SessionDataModal open={open} onClose={() => setOpen(false)} sharedSession={false} canAdminister />
		</>
	);
}

/** The card `layer` opens, which its own Close puts away. */
function Opened({ store, layer, children }: { store: RoomsStore; layer: Layer; children: ReactNode }) {
	const [app] = useState(() => fakeHandle<Browser>({ closeLayer: (kind) => closeLayer(store, kind) }));
	const [first] = useState(layer);
	useLayoutEffect(() => {
		openLayer(store, first);
		return () => closeLayers(store);
	}, [store, first]);
	return <AppActsProvider value={app}>{children}</AppActsProvider>;
}

/** A room's card. */
function Room({ store, dir }: { store: RoomsStore; dir: DirView | null }) {
	useState(() => {
		if (dir == null) return;
		const conv = managedRoom(store, dir.id);
		put(store, conv);
		store.set({ activeKey: conv.key });
	});
	return (
		<Opened
			store={store}
			layer={{ kind: "conversation", pane: "capabilities", leaving: false, request: 0 }}
		>
			<ConvCard />
		</Opened>
	);
}

/** The peering pane beside a room whose link it can publish. */
function Peering({ store, dir }: { store: RoomsStore; dir: DirId }) {
	useState(() => {
		patchDir(store, dir, { session: "connected" });
		const room = ensureRoom(store, dir, "library", { persistId: "library", policy: OPEN_ROOM_POLICY });
		put(store, { ...room, linkToken: "library-link" });
	});
	return <PeeringPane state={{ publications: [] }} />;
}

const noop = () => {};

/** One operator row, which asks before it acts. */
function OperatorRow({ request }: { request: () => Promise<string> }) {
	const acts = useOperatorActs("first");
	return (
		<>
			{acts.asker("link", operatorRevokeAsk)}
			{acts.confirm("link", {
				say: operatorLinkRemoveEffect,
				label: operatorLinkRemove,
				request,
				about: "plans",
			})}
			<button type="button" id="putAway" onClick={() => acts.dismiss(["link"])}>Put away</button>
		</>
	);
}

/** The one answer that says the host did not take a deployment request. */
const HOST_REFUSED = "The deployment changed before this was sent. Check the latest report.";

/** The deployment page over one bot the host offers to restore. A press on its
 * way back to the operator page leaves the request running, and another returns. */
function DeploymentPane({ ask, store }: { store: RoomsStore; ask: () => Promise<void> }) {
	const [open, setOpen] = useState(true);
	const [covered, setCovered] = useState(false);
	// Each pane is another Operator link, so it starts with no request of its own.
	const [selection] = useState(() => crypto.randomUUID());
	const [looks, setLooks] = useState(false);
	useLayoutEffect(() => {
		const previous = store.get().opsSelections;
		store.set({ opsSelections: { ...previous, operator: looks ? null : selection }, deploymentAsked: null });
		return () => store.set({ opsSelections: previous, deploymentAsked: null });
	}, [store, looks, selection]);
	const verified = useRef(false);
	const failing = useRef(false);
	const approved = useRef(false);
	const [acts] = useState(() => {
		const ready = Object.fromEntries(
			Object.entries(deploymentReview.conditions).map((
				[key, row],
			) => [key, { ...row, status: "current", messages: [], needs: [] }]),
		);
		return fakeHandle<ComponentProps<typeof SessionActsProvider>["value"]>({
			deploymentSnapshot: () =>
				failing.current ? Promise.reject(new Error("the link dropped")) : Promise.resolve({
					...deploymentReview,
					conditions: { ...ready, "bot/desk": { ...ready["bot/desk"], status: "pending" } },
					offers: approved.current ? {} : { "bot/desk": true },
					...(approved.current ? { active: { request: "b".repeat(32), node: "bot/desk" } } : {}),
					receipts: verified.current ? [{ request: "a".repeat(32), node: "bot/desk", verified: true }] : [],
					revision: "a".repeat(32),
					updated: Date.now(),
					summary: "Changes are waiting for approval.",
				}),
			runOperatorInventoryAction: (_selection, request) => request(),
			requestDeployment: () =>
				ask().then(
					() => null,
					({ message }: Error) => ({ why: message, unanswered: message !== HOST_REFUSED }),
				),
		});
	});
	return (
		<SessionActsProvider value={acts}>
			<Surface shown={!covered}>
				{open && <Deployment link="directory" selection={looks ? null : selection} />}
			</Surface>
			<button type="button" id="deploymentCover" onClick={() => setCovered((held) => !held)}>Cover</button>
			<button type="button" id="deploymentLeave" onClick={() => setOpen((shown) => !shown)}>Leave</button>
			<button type="button" id="deploymentFail" onClick={() => void (failing.current = !failing.current)}>
				Fail
			</button>
			<button type="button" id="deploymentLook" onClick={() => setLooks((held) => !held)}>Look</button>
			<button type="button" id="deploymentApprove" onClick={() => void (approved.current = true)}>
				Approve it
			</button>
			<button type="button" id="deploymentVerify" onClick={() => void (verified.current = true)}>Verify</button>
		</SessionActsProvider>
	);
}

/** The one answer that also ends the change, as a lost receipt does. */
const CHANGE_ENDED = "nobody can say";

/** The card of unresolved changes over ones that wait to be finished. Letting
 * go of the one named "stuck" waits for its answer, and any other goes at once. */
function Recovery({ ask, changes }: { ask: () => Promise<void>; changes: readonly string[] }) {
	const [open, setOpen] = useState(true);
	const [session] = useState(() => {
		const listeners = new Set<EndingListener>();
		const watching = new Set<() => void>();
		const pending = [...changes];
		return fakeHandle<RoomsSession>({
			subscribe: (heard) => {
				watching.add(heard);
				return () => watching.delete(heard);
			},
			pending,
			recoverable: pending,
			releaseOperation: async (id) => {
				if (id === "stuck") await ask();
				pending.splice(pending.indexOf(id), 1);
				for (const heard of watching) heard();
				return "released";
			},
			pendingOperations: fakeHandle<RoomsSession["pendingOperations"]>([]),
			updatesRetrying: false,
			updatesFailure: null,
			requests: fakeHandle<RoomsSession["requests"]>({ pending: [], recoverable: [], diagnostics: [] }),
			effects: fakeHandle<RoomsSession["effects"]>({
				diagnostics: [],
				onEnded: (listener) => {
					listeners.add(listener);
					return () => listeners.delete(listener);
				},
			}),
			request: () => Promise.resolve([]) as Promise<never>,
			completeOperation: (id) =>
				ask().catch((error: Error) => {
					if (error.message === CHANGE_ENDED) {
						for (const heard of listeners) heard(id, "receipt-lost", error);
					}
					throw error;
				}),
		});
	});
	return (
		<SessionProvider value={session}>
			<button type="button" id="recoveryOpen" onClick={() => setOpen(true)}>Unresolved changes</button>
			<SessionRecoveryModal offered open={open} onClose={() => setOpen(false)} dismissWhenEmpty={false} />
		</SessionProvider>
	);
}

/** The operator page's search, over a directory that holds every answer. */
function Search({ ask }: { ask: () => Promise<void> }) {
	const [held, setHeld] = useState("");
	const [acts] = useState(() =>
		fakeHandle<ComponentProps<typeof SessionActsProvider>["value"]>({
			operatorActivity: createOperatorActivity(),
			searchOperator: (_selection, search) =>
				ask().then(() => {
					setHeld(search ?? "");
					return "";
				}, (error: Error) => error.message),
		})
	);
	// New lists come with each search that is answered.
	const lists = useMemo(() => ({ held }), [held]);
	return (
		<SessionActsProvider value={acts}>
			<OperatorActivityProvider>
				<OperatorSearch
					selection="first"
					search={held}
					lists={lists}
					onSettled={noop}
				/>
			</OperatorActivityProvider>
		</SessionActsProvider>
	);
}

/** A sweep of the references a search matched, whose first batch leaves some. */
function Sweep({ ask }: { ask: () => Promise<void> }) {
	const [acts] = useState(() =>
		fakeHandle<ComponentProps<typeof SessionActsProvider>["value"]>({
			operatorActivity: createOperatorActivity(),
			operatorReach: {
				hold: () => () => ask().then(() => ({ retired: 100, remaining: 500, refused: "" })),
				selection: () => "first",
				refresh: () => Promise.resolve(),
			},
		})
	);
	return (
		<SessionActsProvider value={acts}>
			<OperatorActivityProvider>
				<OperatorSweep
					category="references"
					words={referencesRetiring}
					inventory={fakeHandle<RoomsOperatorState>({
						selection: "first",
						search: "old",
						filter: "",
						totals: { ...fakeHandle<RoomsOperatorState["totals"]>({}), references: 600 },
						next: { ...fakeHandle<RoomsOperatorState["next"]>({}), references: "more" },
					})}
					scopeReady
				/>
			</OperatorActivityProvider>
		</SessionActsProvider>
	);
}

/** A bridged room's identity form, whose first read has still to answer. */
function BridgeRead({ ask }: { ask: () => Promise<void> }) {
	const [acts] = useState(() =>
		fakeHandle<ComponentProps<typeof SessionActsProvider>["value"]>({ bridgeForm: () => ask().then(() => form) })
	);
	const [seat, setSeat] = useState(0);
	return (
		<SessionActsProvider value={acts}>
			<button type="button" id="seatMoves" onClick={() => setSeat((held) => held + 1)}>Move</button>
			<BridgeIdentityForm
				conv={fakeHandle<RoomConv>({ key: "irc", membership: { state: "joined" } })}
				identity={{ mark: "ROOMS", network: "rooms" }}
				connected
				stateKey={String(seat)}
			/>
		</SessionActsProvider>
	);
}

/** A form whose typed words are asked about before an act that takes a while. */
function Question({ ask }: { ask: () => Promise<void> }) {
	const commitments = useCommitments();
	const [typed, setTyped] = useState("words");
	useChangeGroup("late-question", { dirty: typed !== "", discard: () => setTyped("") });
	return (
		<>
			<button type="button" id="questionAct" onClick={() => commitments.request(() => ask().catch(() => {}))}>
				Act
			</button>
			<button type="button" id="questionType" onClick={() => setTyped("more")}>Type</button>
		</>
	);
}

export function LateControls({ shown, store, direct, ask }: {
	shown: LateControl;
	store: RoomsStore;
	direct: DmConv;
	/** Starts an act the proof settles later. */
	ask: () => Promise<void>;
}) {
	const [forms] = useState(() => new UnsavedForms());
	const [session] = useState(() =>
		fakeHandle<RoomsSession>({
			permits: () => true,
			current: null,
			subscribe: () => () => {},
			management: fakeHandle<AccessControls>({
				held: [revoked],
				issue: null,
				subscribe: () => () => {},
				getVersion: () => 0,
				moves: () => 0,
				removal: () => null,
				narrowerPending: () => NO_MANAGEMENT,
				forget: ask,
				giveUpNarrower: ask,
				share: () => ask().then(() => ""),
				answer: (_control, press) =>
					press().then(() => null, (error: Error) => ({ said: error.message, error, moves: 0 })),
			}),
		})
	);
	const { dirs, homeDirectory } = store.get();
	const nothing = () => {};
	const controls: Record<LateControl, () => React.ReactNode> = {
		directory: () => (
			<Opened store={store} layer={{ kind: "directory", dir: direct.dir, leaving: false }}>
				<DirectoryCard />
			</Opened>
		),
		room: () => <Room store={store} dir={dirs.get(direct.dir) ?? null} />,
		direct: () => (
			<DirectMessages
				roomPanel={{ id: "newRoom", open: false, onOpen: nothing }}
				convs={new Map([[direct.key, direct]])}
				unreads={new Map()}
				activeKey={null}
				inARoom
				dirs={dirs}
				home={homeDirectory}
				shows={() => true}
				open={false}
				onOpen={nothing}
				onSubmit={nothing}
				onSelect={nothing}
				onAbout={nothing}
			/>
		),
		profile: () => <MemberProfileEditor room="lobby" profile={undefined} onWriting={nothing} onSave={ask} />,
		bridge: () => (
			<BridgeFormView
				form={form}
				idPrefix="late"
				connected
				onAct={() => ask().then(() => "", (error: Error) => error.message)}
			/>
		),
		peering: () => <Peering store={store} dir={direct.dir} />,
		accessRow: () => <SessionAccessModal open onClose={nothing} />,
		accessCard: () => <SessionGrantEditModal control={revoked} open onClose={nothing} />,
		accessName: () => <NamedAccess />,
		share: () => <ShareControl control={reachable} />,
		shareLink: () => <ShareControl control={reachable} />,
		history: () => <HistorySettings canConfigure canRead keepHistory archiveTarget={peer} />,
		archive: () => <HistorySettings canConfigure canRead keepHistory archiveTarget={peer} />,
		suspended: () => <SuspendedEdit />,
		sessionData: () => <SessionData />,
		operator: () => (
			<OperatorActivityProvider>
				<OperatorRow request={() => ask().then(() => "")} />
			</OperatorActivityProvider>
		),
		deployment: () => <DeploymentPane ask={ask} store={store} />,
		recovery: () => <Recovery ask={ask} changes={["change"]} />,
		recoverySeveral: () => <Recovery ask={ask} changes={["first", "stuck", "third"]} />,
		search: () => <Search ask={ask} />,
		bridgeRead: () => <BridgeRead ask={ask} />,
		sweep: () => <Sweep ask={ask} />,
		question: () => <Question ask={ask} />,
		choice: () => <Choosing ask={ask} />,
	};
	return (
		<MemoryRouter>
			<SessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<div id="late">{controls[shown]()}</div>
					<CommitmentPrompt />
				</CommitmentProvider>
			</SessionProvider>
		</MemoryRouter>
	);
}
