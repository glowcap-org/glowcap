// Everything the conversation card draws under its head: the facts, the room's
// tabs, archive history, and the leave question. The card's dialog shell stays
// in the shell graph and this body loads inside it, so the dialog opens at
// once and a slow or failed load is explained within it.

import { SurfaceScope } from "../controls/Menu.tsx";
import { Fragment, type ReactNode, useState } from "react";
import { useShallow } from "zustand/react/shallow";
import type { BridgeGateway } from "../../../lib/bridge/gateway.ts";
import type { AdministeredBridge } from "../state/operations/capabilities.ts";
import { type RoomConv, roomSeat, type SessionConv } from "../state/chat/conversation.ts";
import { canWatchInstead } from "../state/rooms/room_policy.ts";
import { memberIdentity } from "../state/rooms/member_identity.ts";
import type { DirView } from "../state/rooms/directory.ts";
import { useConversationMembers, useRoomPlace, useRoomsState, useSessionPermission } from "../state/use_state.ts";
import { leavingLoses, type LeavingLosses, standingFor } from "../state/all.ts";
import { watchRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../behavior/late_refusal.ts";
import { useSessionActs } from "../session/acts.ts";
import { Confirm } from "../controls/Confirm.tsx";
import { Button } from "../controls/Button.tsx";
import { leaveConversationRefused } from "../rooms/leaving.ts";
import { StandingMenu } from "../rooms/Standing.tsx";
import { ConvFacts } from "./ConvFacts.tsx";
import { roomCalled } from "../content/text.ts";
import { arriving, kept } from "../behavior/lazy.ts";
import { LatePart, OneWait } from "../controls/Loading.tsx";
import { Said } from "../controls/Said.tsx";
import { type TabFace, Tabs } from "../controls/Tabs.tsx";
import { DmArchiveHistory, RoomArchiveHistory } from "./ArchiveHistory.tsx";
import { bridgedOrigin, roomPublication } from "../state/rooms/dirs.ts";
import type { ConversationPane } from "../state/view/layers.ts";
import { useCommitments, useConfirmedAct } from "../behavior/commitment.tsx";
import { onOperations } from "../state/operations/address.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import {
	leaveDeletesRoom,
	leaveDmAsk,
	leaveDmCommit,
	leaveDmSay,
	leavePrivateRoomSay,
	leaveRoomAsk,
	leaveRoomCommit,
	leaveRoomSay,
	watchInstead,
	watchInsteadBusy,
} from "../../../lib/text/conversation_card.ts";
import {
	directoryLeaveKeep,
	leaveDropsAuthority,
	leaveDropsUnsent,
	memberStanding,
} from "../../../lib/text/conversation.ts";
import { roomAboutTab, roomBridgeName, roomLinksTab, roomModerationTab } from "../../../lib/text/room_authority.ts";

function leaveAsk(conv: SessionConv): string {
	return conv.type === "dm" ? leaveDmAsk : leaveRoomAsk;
}

function leaveCommit(conv: SessionConv): string {
	return conv.type === "dm" ? leaveDmCommit : leaveRoomCommit;
}

function leaveSaid(conv: SessionConv, lost: LeavingLosses): string {
	const said = conv.type === "dm"
		? leaveDmSay(conv.id)
		: lost.room
		? leaveDeletesRoom
		: lost.entry
		? leavePrivateRoomSay(conv.id)
		: leaveRoomSay(roomCalled(conv.id, false));
	return [said, lost.authority && leaveDropsAuthority, lost.unsent && leaveDropsUnsent].filter(Boolean).join(" ");
}

const RoomCapabilities = arriving(
	kept(() => import("./RoomCapabilities.tsx")),
	(module) => module.RoomCapabilities,
);
const BridgeIdentityForm = arriving(
	kept(() => import("./BridgeIdentityForm.tsx")),
	(module) => module.BridgeIdentityForm,
);
const RoomModeration = arriving(
	kept(() => import("./RoomModeration.tsx")),
	(module) => module.RoomModeration,
);

type RoomPane = "about" | "bridge" | "capabilities" | "moderation";

// The fixed room panes. The bridge pane is not among them because its tab
// wears the bridge's own word for itself (its seat badge), which is a live
// value, not a constant: a second bridge names its own tab without a change
// here.
const ABOUT_TAB: TabFace<RoomPane> = {
	id: "about",
	domId: "convcardAboutTab",
	label: roomAboutTab,
	panelId: "convcardAboutPanel",
};
const CAPABILITIES_TAB: TabFace<RoomPane> = {
	id: "capabilities",
	domId: "convcardCapabilitiesTab",
	label: roomLinksTab,
	panelId: "convcardCapabilitiesPanel",
};
const MODERATION_TAB: TabFace<RoomPane> = {
	id: "moderation",
	domId: "convcardModerationTab",
	label: roomModerationTab,
	panelId: "convcardModerationPanel",
};

/** The bridge-identity tab for a member holding a foreign seat, labeled by the
 * bridge's own service badge so it reads as that service rather than as IRC.
 * The label is the room's bridge word (`conv.bridge.badge`), not the seat's
 * state badge, which is the link phase and belongs on the member chip. */
function bridgeTab(serviceBadge: string): TabFace<RoomPane> {
	return { id: "bridge", domId: "convcardBridgeTab", label: serviceBadge, panelId: "convcardBridgePanel" };
}

/** One tab's panel, which comes back into view when something in it is opened.
 * What it holds is drawn, and downloaded, when its reader first turns to it.
 * It stays from then on, so another tab loses nothing typed here. */
function Panel({ tab, pane, tabbed = true, onShow, children }: {
	tab: TabFace<RoomPane>;
	pane: RoomPane;
	tabbed?: boolean;
	onShow(pane: RoomPane): void;
	children: ReactNode;
}) {
	const hidden = pane !== tab.id;
	const [opened, setOpened] = useState(!hidden);
	if (!hidden && !opened) setOpened(true);
	return (
		<div
			id={tab.panelId}
			hidden={hidden}
			role={tabbed ? "tabpanel" : undefined}
			aria-labelledby={tabbed ? tab.domId : undefined}
		>
			<SurfaceScope hidden={hidden} returnTo={tab.domId} onShow={() => onShow(tab.id)}>
				{/* A tab its reader pressed shows its wait at once, for its code and then its first answer. */}
				<OneWait>
					{opened && <LatePart what={tab.label}>{children}</LatePart>}
				</OneWait>
			</SurfaceScope>
		</div>
	);
}

interface CardProps {
	conv: SessionConv;
	dir: DirView | null;
	directory: string;
	named: string;
	asking: boolean;
	setAsking: (asking: boolean) => void;
	initialPane: ConversationPane;
}

/** The bridge lease this room is, when the reader holds the gateway that owns
 * it: what the room's moderation surface needs to retire it. */
function administeredBridgeFor(
	gateway: BridgeGateway | null,
	publicationId: string | undefined,
): AdministeredBridge | null {
	// An empty publication id is "no room yet" on a lease, not an identity, so it
	// must never match a room that also has none.
	if (gateway == null || publicationId == null || publicationId === "") return null;
	for (const connection of gateway.connections) {
		for (const lease of connection.leases) {
			if (lease.publicationId === publicationId) {
				return { connectionId: connection.id, leaseId: lease.id };
			}
		}
	}
	return null;
}

function RoomCardBody(
	{
		conv,
		dir,
		directory,
		named,
		asking,
		setAsking,
		initialPane,
	}: CardProps & { conv: RoomConv },
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const acts = useSessionActs();
	const roster = useConversationMembers(conv.key);
	const place = useRoomPlace(conv);
	const standing = useRoomsState((state) => standingFor(state, conv));
	const administeredBridge = useRoomsState(
		useShallow((state) =>
			conv.dir === state.opsDirs.irc ? administeredBridgeFor(state.irc, conv.publicationId) : null
		),
	);
	const held = conv.grants.has("steward");
	const roomAvailable = conv.membership.state === "joined";
	const canModerate = (held && roomAvailable) || administeredBridge !== null;
	const joined = roomSeat(conv);
	// The roster can arrive before the workspace installs the seat that
	// authorizes a form read.
	const seated = canInteract && joined != null && dir != null ? roster.get(dir.nick) : undefined;
	const bridgeOrigin = bridgedOrigin(dir ?? undefined, conv.publicationId);
	const publication = roomPublication(dir ?? undefined, conv.publicationId);
	const authoritySource = conv.publicationId === undefined ? "local" : publication?.kind ?? "unknown";
	const [chosen, setChosen] = useState<RoomPane>(initialPane);
	// A form being filled in stays up while the room is out of reach, until the
	// reader is seated again and the roster says whether it still applies.
	// RoomCardBody is keyed by room and request. Retain a seat only for
	// the bridge editor, and drop it when the session loses access.
	const [heldSeat, setHeldSeat] = useState<{ seat: NonNullable<typeof seated>["seat"]; stateKey: string } | null>(
		null,
	);
	const seat = seated?.seat;
	const stateKey = `${joined?.key}\u0000${seat?.state}\u0000${seat?.nick}`;
	if (!canInteract || chosen !== "bridge" || (seated !== undefined && seat == null)) {
		if (heldSeat !== null) setHeldSeat(null);
	} else if (seat != null && (heldSeat?.seat !== seat || heldSeat.stateKey !== stateKey)) {
		setHeldSeat({ seat, stateKey });
	}
	const ownSeat = seated !== undefined ? seat : canInteract && chosen === "bridge" ? heldSeat?.seat : undefined;
	const bridge = ownSeat == null ? null : bridgeTab(roomBridgeName(conv.bridge));
	const tabs: TabFace<RoomPane>[] = [
		ABOUT_TAB,
		...(canInteract ? [CAPABILITIES_TAB] : []),
		...(canInteract && canModerate ? [MODERATION_TAB] : []),
		// Last, because it waits for the roster and would push the others over.
		...(bridge != null ? [bridge] : []),
	];
	const pane = !canInteract
		? "about"
		: chosen === "moderation" && !canModerate
		? "capabilities"
		: chosen === "bridge" && ownSeat === undefined
		? "about"
		: chosen;
	const tabbed = tabs.length > 1;
	return (
		<>
			{tabbed && (
				<Tabs
					id="convcardTabs"
					tabs={tabs}
					selected={pane}
					labelledBy="convcardTitle"
					onSelect={setChosen}
				/>
			)}
			<Panel tab={ABOUT_TAB} pane={pane} tabbed={tabbed} onShow={setChosen}>
				<ConvFacts conv={conv} dir={dir} directory={directory} bridgeOrigin={bridgeOrigin} />
				{place !== "watching" && (
					<div className="group well">
						<div className="dircard-standing">
							<span>{memberStanding}</span>
							<StandingMenu
								id="convcardStanding"
								card="conversation-standing"
								own={conv.standing}
								effective={standing}
								follows={directory}
								about={named}
								up
								onSay={(said) => acts.setRoomStanding(conv.key, said)}
								pending={conv.standingPending}
								disabled={!canInteract}
							/>
						</div>
					</div>
				)}
				{canInteract && <RoomArchiveHistory conv={conv} you={dir?.nick ?? ""} />}
				{canInteract && (
					<LeaveControls
						key={conv.key}
						conv={conv}
						asking={asking}
						setAsking={setAsking}
					/>
				)}
			</Panel>
			{canInteract && (
				<Panel tab={CAPABILITIES_TAB} pane={pane} onShow={setChosen}>
					<RoomCapabilities conv={conv} available={roomAvailable} authoritySource={authoritySource} />
				</Panel>
			)}
			{bridge != null && (
				<Panel tab={bridge} pane={pane} onShow={setChosen}>
					<BridgeIdentityForm
						key={conv.key}
						conv={conv}
						identity={memberIdentity(
							dir?.nick ?? "",
							{ online: true, away: "", seat: ownSeat },
							conv.bridge,
						)}
						connected={roomAvailable && seated !== undefined}
						stateKey={seated !== undefined ? stateKey : heldSeat?.stateKey ?? ""}
					/>
				</Panel>
			)}
			{canModerate && (
				<Panel tab={MODERATION_TAB} pane={pane} onShow={setChosen}>
					<RoomModeration
						conv={conv}
						you={dir?.nick ?? ""}
						available={roomAvailable}
						administeredBridge={administeredBridge}
					/>
				</Panel>
			)}
		</>
	);
}

function LeaveControls(
	{ conv, asking, setAsking }: {
		conv: SessionConv;
		asking: boolean;
		setAsking: (asking: boolean) => void;
	},
) {
	const acts = useSessionActs();
	const commitments = useCommitments();
	const confirmed = useConfirmedAct();
	const lost = useRoomsState(useShallow((state) => leavingLoses(state, conv.key)));
	const watching = useAsyncAction(
		() => acts.watchRoom(conv.key),
		useLateRefusal((why) => watchRefused(roomCalled(conv.id, false), why)),
	);
	const leaving = useAsyncAction(
		() => acts.leaveConversation(conv.key),
		useLateRefusal((why) => leaveConversationRefused(conv, why)),
	);
	return asking
		? (
			<>
				<Confirm
					id="convcardLeaveSaid"
					label={leaveAsk(conv)}
					say={leaveSaid(conv, lost)}
					keep={directoryLeaveKeep}
					commit={leaveCommit(conv)}
					keepId="convcardLeaveStay"
					commitId="convcardLeave"
					busy={leaving.busy}
					waiting={confirmed.waiting}
					onKeep={() => {
						confirmed.withdraw();
						leaving.clear();
						setAsking(false);
					}}
					onCommit={() =>
						// On Operations the page stays, so only what is typed for this
						// conversation goes with it.
						commitments.request(
							() => leaving.run(),
							onOperations() ? { act: confirmed.act } : { act: confirmed.act, leaving: "everything" },
						)}
				/>
				{leaving.why !== "" && <Said id="convcardLeaveWhy" kind="failure">{leaving.why}</Said>}
			</>
		)
		: (
			<>
				<div className="actions">
					{conv.type === "room" && canWatchInstead(conv) && (
						<Button
							id="convcardWatch"
							variant="quiet"
							busy={watching.busy}
							busyLabel={watchInsteadBusy}
							onClick={() => void watching.run()}
						>
							{watchInstead}
						</Button>
					)}
					<Button id="convcardLeaveAsk" variant="quiet" onClick={() => setAsking(true)}>
						{leaveAsk(conv)}…
					</Button>
				</div>
				{watching.why !== "" && <Said id="convcardWatchWhy" kind="failure">{watching.why}</Said>}
			</>
		);
}

export function ConvBody(
	{ request, ...card }: CardProps & { request: number },
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const { conv, dir, directory, asking, setAsking } = card;
	return conv.type === "room" ? <RoomCardBody key={`${conv.key}:${request}`} {...card} conv={conv} /> : (
		<>
			<ConvFacts conv={conv} dir={dir} directory={directory} />
			{canInteract && (
				<Fragment key={conv.key}>
					{conv.type === "dm" && <DmArchiveHistory conv={conv} />}
					<LeaveControls conv={conv} asking={asking} setAsking={setAsking} />
				</Fragment>
			)}
		</>
	);
}
