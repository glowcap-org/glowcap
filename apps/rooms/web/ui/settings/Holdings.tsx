// What this session can act through now, and which bearer authority it has
// explicitly retained for later. Live references and saved sturdyrefs are two
// custody states, so this panel names both instead of calling configuration a
// capability or pretending durable text is harmless metadata.

import { PRESENTATION, useProgress } from "../behavior/presentation.ts";
import { useCommitments } from "../behavior/commitment.tsx";
import { useEffect, useRef, useState } from "react";
import { Refusal } from "../controls/Refusal.tsx";
import { Said } from "../controls/Said.tsx";
import { Button } from "../controls/Button.tsx";
import { CopyField } from "../controls/Copy.tsx";
import { useRoomsBrowser, useRoomsController } from "../controller/browser.ts";
import { useRoomsSession } from "../controller/session.ts";
import { useAsyncAction } from "../behavior/async_action.ts";
import { useRoomsState } from "../hooks.ts";
import { useLayerOpen } from "../behavior/use_layer.ts";
import type { RoomConv } from "../rooms/conversation.ts";
import { onOperations } from "../ops/address.ts";
import { CapabilitySetForm } from "./CapabilitySet.tsx";
import { IssuedArchiveShares } from "./ArchiveShares.tsx";
import { BotOperator } from "./BotOperator.tsx";
import {
	holdingsCopyAttached,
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
import { holdingsLocalLead, holdingsSharedLead, sessionAccessTitle } from "../../../lib/text/holdings.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { sessionTryNow } from "../../../lib/text/page.ts";
import type { AttachedRoomsControllerSelection } from "../../../lib/rooms_state.ts";

/** The link to the shared session this page shows: the link once it is read,
 * why its read failed with the way to read it again, or that it shows once
 * Rooms reaches the session. Reading again settles into the selection, which
 * shows the link or the new failure, so the press holds no answer of its own. */
export function SessionLinkHolding({ shared }: { shared: AttachedRoomsControllerSelection }) {
	const reread = useAsyncAction((_signal, readAgain: () => Promise<void>) => readAgain());
	const { unread } = shared;
	const slow = useProgress(shared.sturdyref == null && unread == null, PRESENTATION.connection);
	if (shared.sturdyref != null || unread == null) {
		return (
			<>
				<CopyField
					id={shared.sturdyref == null ? undefined : "currentSessionCapability"}
					text={shared.sturdyref ?? null}
					label={holdingsCopyAttached}
				/>
				{slow && <p className="hint">{holdingsLinkPending}</p>}
			</>
		);
	}
	return (
		<Refusal said={holdingsLinkUnread(refusalText(unread.failure))}>
			<Button
				id="currentSessionLinkTryNow"
				variant="quiet"
				busy={reread.busy}
				onClick={() => void reread.run(unread.readAgain)}
			>
				{sessionTryNow}
			</Button>
		</Refusal>
	);
}

export function Holdings() {
	const archiveTarget = useRoomsState((state) => state.archiveTarget);
	const browser = useRoomsBrowser();
	const commitments = useCommitments();
	const session = useRoomsSession();
	const convs = useRoomsState((state) => state.convs);
	const rooms = [...convs.values()].filter((conv) => conv.type === "room");
	const savedRooms = rooms.filter((room) =>
		room.linkToken != null || room.managerToken != null || room.stewardToken != null
	);
	const controller = useRoomsController();
	const shared = controller.kind === "attached" ? controller : null;
	// Opening a saved room may have to reach it first, so its button says it is
	// waiting.
	const openingRef = useRef<string | null>(null);
	const mounted = useRef(true);
	useEffect(() => {
		mounted.current = true;
		return () => {
			mounted.current = false;
		};
	}, []);
	const active = useRoomsState((state) => state.activeKey);
	const settingsOpen = useLayerOpen("settings");
	const settingsRef = useRef(settingsOpen);
	settingsRef.current = settingsOpen;
	const activeRef = useRef(active);
	activeRef.current = active;
	const [opening, setOpening] = useState<string | null>(null);
	const [refused, setRefused] = useState<{ key: string; why: string } | null>(null);
	const openRoomControls = (room: RoomConv) => {
		// The open room stays under its own card.
		const stays = room.key === activeRef.current || onOperations();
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
				browser.closeLayer("settings");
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
			<p className="lead guidance" id="liveHoldingsLegend">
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

			<IssuedArchiveShares archiveTarget={archiveTarget} />
			<BotOperator />

			<h3 className="well-title overline" id="opsLegend">{holdingsOpsTitle}</h3>
			<div className="group well" role="group" aria-labelledby="opsLegend">
				<CapabilitySetForm />
			</div>
		</>
	);
}
