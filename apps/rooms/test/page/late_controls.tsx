// Controls for the notices proof that change something kept elsewhere, each
// drawn by itself so its card or row can go before the answer.
import { type ComponentProps, useState } from "react";
import { MemoryRouter } from "react-router";
import type { BridgeForm } from "../../lib/bridge/form.ts";
import { BridgeFormView } from "../../web/ui/cards/BridgeFormView.tsx";
import { DirectoryCard } from "../../web/ui/cards/DirectoryCard.tsx";
import { MemberProfileEditor } from "../../web/ui/cards/MemberProfileEditor.tsx";
import { CommitmentPrompt, CommitmentProvider } from "../../web/ui/commitment.tsx";
import { RoomsBrowserProvider } from "../../web/ui/controller/browser.ts";
import type { DmConv } from "../../web/ui/conversation.ts";
import { operatorLinkRemove, operatorLinkRemoveEffect, operatorRemoveAsk } from "../../lib/text/operator.ts";
import { useOperatorActs } from "../../web/ui/ops/operator_acts.tsx";
import { OperatorActivityProvider } from "../../web/ui/ops/operator_activity.tsx";
import { PeeringPane } from "../../web/ui/ops/Peering.tsx";
import type { ManagedAccess } from "../../web/ui/session/managed/access.ts";
import { type GrantView, type ManagementView, NO_MANAGEMENT } from "../../web/ui/session/managed/access_powers.ts";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import type { DescribedControl } from "../../web/ui/session/managed/held_control.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { SessionAccessModal } from "../../web/ui/settings/SessionAccess.tsx";
import { ArchiveHolding, HistorySettings } from "../../web/ui/settings/History.tsx";
import { SessionDataModal } from "../../web/ui/settings/SessionData.tsx";
import { SessionGrantEditModal } from "../../web/ui/settings/SessionGrantEdit.tsx";
import { ShareControl } from "../../web/ui/settings/ShareControl.tsx";
import { DirectMessages } from "../../web/ui/sidebar/dms.tsx";
import type { PageProjection } from "../../web/ui/store/projection.ts";
import { UnsavedForms } from "../../web/ui/unsaved_forms.ts";
import { fakeHandle } from "../support/managed_link.ts";
import type { RoomsManagedControl } from "../../../../zig-out/wasm/rooms/rooms_browser.js";

export type LateControl =
	| "directory"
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
	| "sessionData"
	| "operator";

type Browser = ComponentProps<typeof RoomsBrowserProvider>["value"];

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

const peer = { kind: "peer", label: "shelf", status: "connected", error: "" } as const;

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

/** A directory's card, which its own Close puts away. */
function Directory({ dir, homeDirectory }: Pick<ComponentProps<typeof DirectoryCard>, "dir" | "homeDirectory">) {
	const [open, setOpen] = useState(true);
	const [browser] = useState(() => fakeHandle<Browser>({ aboutDirectory: () => setOpen(false) }));
	return (
		<RoomsBrowserProvider value={browser}>
			<DirectoryCard
				canInteract
				dir={open ? dir : null}
				mark={undefined}
				standing=""
				homeDirectory={homeDirectory}
				askingLeave={false}
				onLayer={() => {}}
			/>
		</RoomsBrowserProvider>
	);
}

/** One operator row, which asks before it acts. */
function OperatorRow({ request }: { request: () => Promise<string> }) {
	const acts = useOperatorActs("first");
	return (
		<>
			{acts.asker("link", operatorRemoveAsk)}
			{acts.confirm("link", operatorLinkRemoveEffect, operatorLinkRemove, request, "plans")}
			{acts.why.link}
			<button type="button" id="putAway" onClick={() => acts.dismiss(["link"])}>Put away</button>
		</>
	);
}

export function LateControls({ shown, projection, direct, ask }: {
	shown: LateControl;
	projection: PageProjection;
	direct: DmConv;
	/** Starts an act the proof settles later. */
	ask: () => Promise<void>;
}) {
	const [forms] = useState(() => new UnsavedForms());
	const [session] = useState(() =>
		fakeHandle<ManagedRoomsSession>({
			permits: () => true,
			management: fakeHandle<ManagedAccess>({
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
	const { dirs, homeDirectory } = projection.get();
	const nothing = () => {};
	const controls: Record<LateControl, () => React.ReactNode> = {
		directory: () => <Directory dir={dirs.get(direct.dir) ?? null} homeDirectory={homeDirectory} />,
		direct: () => (
			<DirectMessages
				canInteract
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
				onClose={ask}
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
		peering: () => (
			<PeeringPane
				state={{ publications: [] }}
				sources={[{ key: "plans", room: "plans", directory: "elsewhere" }]}
			/>
		),
		accessRow: () => <SessionAccessModal open onClose={nothing} />,
		accessCard: () => <SessionGrantEditModal control={revoked} open onClose={nothing} />,
		accessName: () => <NamedAccess />,
		share: () => <ShareControl control={reachable} />,
		shareLink: () => <ShareControl control={reachable} />,
		history: () => <HistorySettings canConfigure canRead keepHistory archiveTarget={peer} />,
		archive: () => <ArchiveHolding archiveTarget={peer} />,
		sessionData: () => <SessionData />,
		operator: () => (
			<OperatorActivityProvider>
				<OperatorRow request={() => ask().then(() => "")} />
			</OperatorActivityProvider>
		),
	};
	return (
		<MemoryRouter>
			<ManagedSessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<div id="late">{controls[shown]()}</div>
					<CommitmentPrompt />
				</CommitmentProvider>
			</ManagedSessionProvider>
		</MemoryRouter>
	);
}
