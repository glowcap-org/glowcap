// Everything the conversation card draws under its head: the facts, the room's
// tabs, archive history, and the leave question. The card's dialog shell stays
// in the shell graph and this body loads inside it, so the dialog opens at
// once and a slow or failed load is explained within it.

import { SurfaceScope } from "../Menu.tsx";
import { Fragment, useRef, useState } from "react";
import type { AdministeredBridge } from "../ops/capabilities.ts";
import type { RoomConv, SessionConv } from "../conversation.ts";
import type { DirView } from "../directory.ts";
import { useConversationMembers, useRoomsState } from "../hooks.ts";
import { leavingDrops } from "../store.ts";
import { closeDmRefused, leaveRefused } from "../../../lib/text/controls.ts";
import { useLateRefusal } from "../late_refusal.ts";
import { useRoomsSession } from "../controller/session.ts";
import { Confirm } from "../Confirm.tsx";
import { Button } from "../Button.tsx";
import { StandingMenu } from "../Standing.tsx";
import { ConvFacts } from "./ConvFacts.tsx";
import { RoomCapabilities } from "./RoomCapabilities.tsx";
import { RoomModeration } from "./RoomModeration.tsx";
import { BridgeIdentityForm } from "./BridgeIdentityForm.tsx";
import { roomCalled } from "../text.ts";
import { Said } from "../Said.tsx";
import { type TabFace, Tabs } from "../Tabs.tsx";
import type { ArchiveShareView } from "../archive_model.ts";
import { DmArchiveHistory, RoomArchiveHistory } from "./ArchiveHistory.tsx";
import { bridgedOrigin, roomPublication } from "../store/dirs.ts";
import { useCommitments, useConfirmedAct } from "../commitment.tsx";
import { onOperations } from "../ops/address.ts";
import { useAsyncAction } from "../async_action.ts";
import {
	leaveDmAsk,
	leaveDmCommit,
	leaveDmSay,
	leavePrivateRoomSay,
	leaveRoomAsk,
	leaveRoomCommit,
	leaveRoomSay,
} from "../../../lib/text/conversation_card.ts";
import { directoryLeaveKeep, leaveDropsUnsent, memberStanding } from "../../../lib/text/conversation.ts";
import { roomAboutTab, roomBridgeDefault, roomLinksTab, roomModerationTab } from "../../../lib/text/room_authority.ts";

function leaveAsk(conv: SessionConv): string {
	return conv.type === "dm" ? leaveDmAsk : leaveRoomAsk;
}

function leaveCommit(conv: SessionConv): string {
	return conv.type === "dm" ? leaveDmCommit : leaveRoomCommit;
}

function leaveSaid(conv: SessionConv): string {
	if (conv.type === "dm") return leaveDmSay(conv.id);
	if (conv.held) return leavePrivateRoomSay(conv.id);
	return leaveRoomSay(roomCalled(conv.id, false));
}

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

function RoomCardBody(
	{
		conv,
		dir,
		directory,
		named,
		standing,
		follows,
		asking,
		setAsking,
		initialPane,
		administeredBridge,
		canInteract,
	}: {
		conv: RoomConv;
		dir: DirView | null;
		directory: string;
		named: string;
		standing: string;
		follows: string;
		asking: boolean;
		setAsking: (asking: boolean) => void;
		initialPane: "about" | "bridge" | "capabilities";
		administeredBridge: AdministeredBridge | null;
		canInteract: boolean;
	},
) {
	const session = useRoomsSession();
	const roster = useConversationMembers(conv.key);
	const held = conv.grants.has("steward");
	const roomAvailable = conv.membership === "joined";
	const canModerate = (held && roomAvailable) || administeredBridge !== null;
	// The roster can arrive before the workspace installs the seat that
	// authorizes a form read.
	const seated = canInteract && conv.seat != null && dir != null ? roster.get(dir.nick) : undefined;
	const bridgeOrigin = bridgedOrigin(dir ?? undefined, conv.publicationId);
	const publication = roomPublication(dir ?? undefined, conv.publicationId);
	const authoritySource = conv.publicationId === undefined ? "local" : publication?.kind ?? "unknown";
	const [chosen, setChosen] = useState<RoomPane>(initialPane);
	// A form being filled in stays up while the room is out of reach, until the
	// reader is seated again and the roster says whether it still applies.
	const lastSeat = useRef<{ key: string; seat: NonNullable<typeof seated>["seat"]; stateKey: string }>(null);
	if (seated !== undefined) {
		const { seat } = seated;
		lastSeat.current = {
			key: conv.key,
			seat,
			stateKey: `${conv.seat?.key}\u0000${seat?.state}\u0000${seat?.nick}`,
		};
	}
	const ownSeat = seated !== undefined || (canInteract && chosen === "bridge" && lastSeat.current?.key === conv.key)
		? lastSeat.current?.seat
		: undefined;
	const tabs: TabFace<RoomPane>[] = [
		ABOUT_TAB,
		...(canInteract ? [CAPABILITIES_TAB] : []),
		...(canInteract && canModerate ? [MODERATION_TAB] : []),
		// Last, because it waits for the roster and would push the others over.
		...(ownSeat != null ? [bridgeTab(conv.bridge?.badge ?? roomBridgeDefault)] : []),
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
			<div
				id="convcardAboutPanel"
				hidden={pane !== "about"}
				role={tabbed ? "tabpanel" : undefined}
				aria-labelledby={tabbed ? "convcardAboutTab" : undefined}
			>
				<SurfaceScope hidden={pane !== "about"} returnTo="convcardAboutTab" onShow={() => setChosen("about")}>
					<ConvFacts conv={conv} dir={dir} directory={directory} bridgeOrigin={bridgeOrigin} />
					<div className="group well">
						<div className="dircard-standing">
							<span>{memberStanding}</span>
							<StandingMenu
								id="convcardStanding"
								card="conversation-standing"
								own={conv.standing}
								effective={standing}
								follows={follows}
								about={named}
								up
								onSay={(said) => session.setRoomStanding(conv.key, said)}
								pending={conv.standingPending}
								disabled={!canInteract}
							/>
						</div>
					</div>
					{canInteract && <RoomArchiveHistory conv={conv} you={dir?.nick ?? ""} />}
					{canInteract && (
						<LeaveControls
							key={conv.key}
							conv={conv}
							asking={asking}
							setAsking={setAsking}
						/>
					)}
				</SurfaceScope>
			</div>
			{canInteract && (
				<div
					id="convcardCapabilitiesPanel"
					hidden={pane !== "capabilities"}
					role="tabpanel"
					aria-labelledby="convcardCapabilitiesTab"
				>
					<SurfaceScope
						hidden={pane !== "capabilities"}
						returnTo="convcardCapabilitiesTab"
						onShow={() => setChosen("capabilities")}
					>
						<RoomCapabilities conv={conv} available={roomAvailable} authoritySource={authoritySource} />
					</SurfaceScope>
				</div>
			)}
			{ownSeat !== undefined && (
				<div
					id="convcardBridgePanel"
					hidden={pane !== "bridge"}
					role="tabpanel"
					aria-labelledby="convcardBridgeTab"
				>
					<SurfaceScope
						hidden={pane !== "bridge"}
						returnTo="convcardBridgeTab"
						onShow={() => setChosen("bridge")}
					>
						<BridgeIdentityForm
							key={conv.key}
							conv={conv}
							connected={roomAvailable && seated !== undefined}
							stateKey={lastSeat.current?.stateKey ?? ""}
						/>
					</SurfaceScope>
				</div>
			)}
			{canModerate && (
				<div
					id="convcardModerationPanel"
					hidden={pane !== "moderation"}
					role="tabpanel"
					aria-labelledby="convcardModerationTab"
				>
					<SurfaceScope
						hidden={pane !== "moderation"}
						returnTo="convcardModerationTab"
						onShow={() => setChosen("moderation")}
					>
						<RoomModeration
							conv={conv}
							you={dir?.nick ?? ""}
							available={roomAvailable}
							administeredBridge={administeredBridge}
						/>
					</SurfaceScope>
				</div>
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
	const session = useRoomsSession();
	const commitments = useCommitments();
	const confirmed = useConfirmedAct();
	const drops = useRoomsState((state) => leavingDrops(state, conv.key));
	const leaving = useAsyncAction(
		() => session.endConv(),
		useLateRefusal((why) =>
			conv.type === "dm" ? closeDmRefused(conv.id, why) : leaveRefused(roomCalled(conv.id, conv.held), why)
		),
	);
	return asking
		? (
			<>
				<Confirm
					id="convcardLeaveSaid"
					label={leaveAsk(conv)}
					say={drops ? `${leaveSaid(conv)} ${leaveDropsUnsent}` : leaveSaid(conv)}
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
			<div className="actions">
				<Button id="convcardLeaveAsk" variant="quiet" onClick={() => setAsking(true)}>
					{leaveAsk(conv)}…
				</Button>
			</div>
		);
}

export function ConvBody(
	{
		conv,
		archiveShares,
		dir,
		directory,
		named,
		standing,
		follows,
		asking,
		setAsking,
		initialPane,
		request,
		administeredBridge,
		canInteract,
	}: {
		conv: SessionConv;
		archiveShares: readonly ArchiveShareView[];
		dir: DirView | null;
		directory: string;
		named: string;
		standing: string;
		follows: string;
		asking: boolean;
		setAsking: (asking: boolean) => void;
		initialPane: "about" | "bridge" | "capabilities";
		request: number;
		administeredBridge: AdministeredBridge | null;
		canInteract: boolean;
	},
) {
	return conv.type === "room"
		? (
			<RoomCardBody
				key={`${conv.key}:${request}`}
				conv={conv}
				dir={dir}
				directory={directory}
				named={named}
				standing={standing}
				follows={follows}
				asking={asking}
				setAsking={setAsking}
				initialPane={initialPane}
				administeredBridge={administeredBridge}
				canInteract={canInteract}
			/>
		)
		: (
			<>
				<ConvFacts conv={conv} dir={dir} directory={directory} />
				{canInteract && (
					<Fragment key={conv.key}>
						{conv.type === "dm" && <DmArchiveHistory conv={conv} shares={archiveShares} />}
						<LeaveControls conv={conv} asking={asking} setAsking={setAsking} />
					</Fragment>
				)}
			</>
		);
}
