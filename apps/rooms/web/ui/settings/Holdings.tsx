// What this session can act through now, and which bearer authority it has
// explicitly retained for later. Live references and saved sturdyrefs are two
// custody states, so this panel names both instead of calling configuration a
// capability or pretending durable text is harmless metadata.

import { useCommitments } from "../commitment.tsx";
import { useEffect, useRef, useState } from "react";
import { Said } from "../Said.tsx";
import { Button } from "../Button.tsx";
import { CopyField } from "../Copy.tsx";
import type { ArchiveTargetView } from "../archive_model.ts";
import { useRoomsBrowser, useRoomsController } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useAsyncAction } from "../async_action.ts";
import { useRoomsState } from "../hooks.ts";
import type { RoomConv } from "../conversation.ts";
import { opsAddressOf } from "../ops/address.ts";
import { pagePath } from "../page_base.ts";
import { CapabilitySetForm } from "./CapabilitySet.tsx";
import { ArchiveHolding } from "./History.tsx";
import { IssuedArchiveShares } from "./ArchiveShares.tsx";
import { BotOperator } from "./BotOperator.tsx";
import { sharedRoomsSession } from "../../../lib/workspace_view.ts";
import {
	holdingsCopyAttached,
	holdingsCopyHosted,
	holdingsEntryLink,
	holdingsLinkPending,
	holdingsLinkUnread,
	holdingsManager,
	holdingsModerator,
	holdingsOpenRoomControls,
	holdingsSavedEmpty,
	holdingsSavedTitle,
} from "../../../lib/text/session_settings.ts";
import { holdingsOpsTitle } from "../../../lib/text/session_places.ts";
import { holdingsLocalLead, holdingsSharedLead } from "../../../lib/text/ops.ts";
import { sessionAccessTitle } from "../../../lib/text/settings.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { sessionTryNow } from "../../../lib/text/page.ts";
import type { SharedRoomsControllerSelection } from "../../../lib/rooms_state.ts";

/** The link to the shared session this page shows: the link once it is read,
 * why its read failed with the way to read it again, or that it shows once
 * Rooms reaches the session. Reading again settles into the selection, which
 * shows the link or the new failure, so the press holds no answer of its own. */
export function SessionLinkHolding({ shared }: { shared: SharedRoomsControllerSelection }) {
	const reread = useAsyncAction((_signal, readAgain: () => Promise<void>) => readAgain());
	if (shared.sturdyref != null) {
		return (
			<CopyField
				id="currentSessionCapability"
				text={shared.sturdyref}
				label={shared.kind === "hosted" ? holdingsCopyHosted : holdingsCopyAttached}
			/>
		);
	}
	const unread = shared.kind === "attached" ? shared.unread : undefined;
	if (unread == null) return <p className="hint">{holdingsLinkPending}</p>;
	return (
		<>
			<Said kind="failure">{holdingsLinkUnread(refusalText(unread.failure))}</Said>
			<div className="actions">
				<Button
					id="currentSessionLinkTryNow"
					variant="quiet"
					busy={reread.busy}
					onClick={() => void reread.run(unread.readAgain)}
				>
					{sessionTryNow}
				</Button>
			</div>
		</>
	);
}

export function Holdings({ archiveTarget }: { archiveTarget: ArchiveTargetView }) {
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const session = useRoomsSession();
	const convs = useRoomsState((state) => state.convs);
	const rooms = [...convs.values()].filter((conv): conv is RoomConv => conv.type === "room");
	const savedRooms = rooms.filter((room) =>
		room.linkToken != null || room.managerToken != null || room.stewardToken != null
	);
	const controller = useRoomsController();
	const shared = sharedRoomsSession(controller);
	// Opening a saved room may have to reach it first, and until it does this
	// button was the one control here that said nothing at all: the press
	// landed, the wait was silent, and a reader with a slow directory had no
	// reason not to press it again. The refusal already had somewhere to go.
	const openingRef = useRef<string | null>(null);
	const mounted = useRef(true);
	useEffect(() => {
		mounted.current = true;
		return () => {
			mounted.current = false;
		};
	}, []);
	const active = useRoomsState((state) => state.activeKey);
	const settingsOpen = useRoomsState((state) => state.settingsOpen);
	const settingsRef = useRef(settingsOpen);
	settingsRef.current = settingsOpen;
	const activeRef = useRef(active);
	activeRef.current = active;
	const [opening, setOpening] = useState<string | null>(null);
	const [refused, setRefused] = useState<{ key: string; why: string } | null>(null);
	const openRoomControls = (room: RoomConv) => {
		// An Operations page stays under the card, and so does the room it is about.
		const stays = room.key === activeRef.current || opsAddressOf(pagePath()).on;
		commitments.request(() => reachRoomControls(room), stays ? {} : { leaving: "everything" });
	};
	const reachRoomControls = (room: RoomConv) => {
		if (openingRef.current !== null) return;
		openingRef.current = room.key;
		setOpening(room.key);
		setRefused(null);
		void session.openConv(room.key).then(() => {
			if (!mounted.current || !settingsRef.current || activeRef.current !== room.key) return;
			commitments.request(() => {
				browser.closeSettings();
				browser.aboutConversation("capabilities");
			});
		}, (cause) => {
			if (mounted.current && settingsRef.current) setRefused({ key: room.key, why: refusalText(cause) });
		})
			.finally(() => {
				openingRef.current = null;
				if (mounted.current) setOpening(null);
			});
	};

	return (
		<>
			<p className="lead" id="liveHoldingsLegend">
				{shared != null ? holdingsSharedLead : holdingsLocalLead}
			</p>
			{shared != null && (
				<>
					<h3 className="well-title overline" id="sessionHoldingLegend">{sessionAccessTitle}</h3>
					<div className="group well" role="group" aria-labelledby="sessionHoldingLegend">
						<SessionLinkHolding shared={shared} />
					</div>
				</>
			)}

			<h3 className="well-title overline" id="savedHoldingsLegend">{holdingsSavedTitle}</h3>
			<div className="group well" role="group" aria-labelledby="savedHoldingsLegend">
				{savedRooms.length === 0 ? <p className="empty">{holdingsSavedEmpty}</p> : (
					<ul className="entries">
						{savedRooms.map((room) => (
							<li className="entry" key={room.key}>
								<div className="entry-head" data-one-line>
									<span className="entry-name">{room.id}</span>
									{
										/* Which authority this row is about. The name alone said a
										    room was in here without saying what was held in it, and
										    these three are not the same thing to hold: one gets
										    somebody in, one moderates, one is the room itself. */
									}
									{room.linkToken != null && (
										<span className="tag" data-tone="quiet">{holdingsEntryLink}</span>
									)}
									{room.stewardToken != null && <span className="tag">{holdingsModerator}</span>}
									{room.managerToken != null && (
										<span className="tag" data-tone="warn">{holdingsManager}</span>
									)}
									<div className="actions">
										<Button
											variant="quiet"
											busy={opening === room.key}
											disabled={opening !== null && opening !== room.key}
											onClick={() => openRoomControls(room)}
										>
											{holdingsOpenRoomControls}
										</Button>
									</div>
								</div>
								{refused?.key === room.key && <Said kind="failure">{refused.why}</Said>}
							</li>
						))}
					</ul>
				)}
			</div>

			<ArchiveHolding archiveTarget={archiveTarget} />
			<IssuedArchiveShares archiveTarget={archiveTarget} />
			<BotOperator />

			<h3 className="well-title overline" id="opsLegend">{holdingsOpsTitle}</h3>
			<div className="group well" role="group" aria-labelledby="opsLegend">
				<CapabilitySetForm />
			</div>
		</>
	);
}
