// Controls for the notices proof that change something kept elsewhere, each
// drawn by itself so its card or row can go before the answer.
import { useState } from "react";
import { MemoryRouter } from "react-router";
import type { BridgeForm } from "../../lib/bridge/form.ts";
import { BridgeFormView } from "../../web/ui/cards/BridgeFormView.tsx";
import { DirectoryCard } from "../../web/ui/cards/DirectoryCard.tsx";
import { MemberProfileEditor } from "../../web/ui/cards/MemberProfileEditor.tsx";
import { CommitmentProvider } from "../../web/ui/commitment.tsx";
import type { DmConv } from "../../web/ui/conversation.ts";
import { PeeringPane } from "../../web/ui/ops/Peering.tsx";
import type { ManagedAccess } from "../../web/ui/session/managed/access.ts";
import { type ManagementView, NO_MANAGEMENT } from "../../web/ui/session/managed/access_powers.ts";
import { ManagedSessionProvider } from "../../web/ui/session/managed/context.tsx";
import type { DescribedControl } from "../../web/ui/session/managed/held_control.ts";
import type { ManagedRoomsSession } from "../../web/ui/session/managed/session.ts";
import { SessionAccessModal } from "../../web/ui/settings/SessionAccess.tsx";
import { SessionGrantEditModal } from "../../web/ui/settings/SessionGrantEdit.tsx";
import { ShareControl } from "../../web/ui/settings/ShareControl.tsx";
import { DirectMessages } from "../../web/ui/sidebar/dms.tsx";
import type { PageProjection } from "../../web/ui/store/projection.ts";
import { UnsavedForms } from "../../web/ui/unsaved_forms.ts";
import { fakeHandle } from "../support/managed_link.ts";

export type LateControl =
	| "directory"
	| "direct"
	| "profile"
	| "bridge"
	| "peering"
	| "accessRow"
	| "accessCard"
	| "share";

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
const revoked = held({ available: false });
const reachable = held({ available: true });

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
				answer: (_control, press) =>
					press().then(() => null, (error: Error) => ({ said: error.message, error, moves: 0 })),
			}),
		})
	);
	const { dirs, homeDirectory } = projection.get();
	const nothing = () => {};
	const controls: Record<LateControl, () => React.ReactNode> = {
		directory: () => (
			<DirectoryCard
				canInteract
				dir={dirs.get(direct.dir) ?? null}
				mark={undefined}
				standing=""
				homeDirectory={homeDirectory}
				askingLeave={false}
				onLayer={nothing}
			/>
		),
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
		share: () => <ShareControl control={reachable} />,
	};
	return (
		<MemoryRouter>
			<ManagedSessionProvider value={session}>
				<CommitmentProvider unsavedForms={forms}>
					<div id="late">{controls[shown]()}</div>
				</CommitmentProvider>
			</ManagedSessionProvider>
		</MemoryRouter>
	);
}
