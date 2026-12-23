// The Operations surface in the content cell: one address per held capability.
//
// It is not its own screen. The shell (rail, topbar, Settings) stays up,
// and this surface stands where the conversation stands, so the way back is
// the rail itself and Settings opens over it exactly as it opens over a room.
// An address can be arrived at cold, so the gate lives here: a pane this tab
// holds is drawn, and one it does not hold leads to the one saved
// capability-set editor. Possession, not the address, is what grants the
// server's side.
//
// `OpsRoute` is the navigation logic and draws nothing. This module is what
// `App` puts in the content cell, loaded when the address stands in /ops.

import { lazy, type ReactNode, useEffect } from "react";
import {
	opsEditCapabilitySet,
	opsIndex,
	opsIrcBridgesWhat,
	opsMintedWithFlag,
	opsNeedsAdmin,
	opsNotFoundSaid,
	opsNotFoundTitle,
	opsNothingHeld,
	opsPanesSentence,
} from "../../../lib/text/ops.ts";
import { Link, useNavigate } from "react-router";
import { useShallow } from "zustand/react/shallow";
import { useCommitments } from "../commitment.tsx";
import { useRoomsBrowser } from "../controller/browser.ts";
import { landsHere } from "../lands_here.ts";
import { useRoomsState } from "../hooks.ts";
import { Button } from "../Button.tsx";
import type { OpsHeld } from "./capabilities.ts";
import type { OperationsCapability } from "../application_data.ts";
import { OpsUnread } from "./Head.tsx";
import { peeringSourcesOf } from "../text.ts";
import { operationsTitle } from "../../../lib/text/settings.ts";
import { loadIrcPane, loadListenersPane, loadOpsPane, loadPeeringPane, loadTracePane, prefetch } from "../chunks.ts";
import { OPS_CATALOG } from "./catalog.ts";
import { OPS_PANES, opsAddress, type OpsPaneFace, opsPlaceOf, paneCapsHeld } from "./panes.ts";
import { useSessionPermission } from "../hooks.ts";
import { OperatorPane } from "./OperatorPane.tsx";
import { ErrorBoundary } from "../ErrorBoundary.tsx";
import { DeferredSurface } from "../Loading.tsx";
import { opsListenersLoading, opsPeeredRoomsLoading, opsVisualizerStatusLoading } from "../../../lib/text/ops.ts";

const ListenersPane = lazy(() => loadListenersPane());
const GatewayPane = lazy(() => loadIrcPane());
const PeeringPane = lazy(() => loadPeeringPane());
const TracePane = lazy(() => loadTracePane());

/** A held pane's body: start its chunk as soon as the address stands here,
 * keep the same sheen whether the wait is the chunk or the first answer, and
 * say why when that answer was refused. */
function HeldPane(
	{ id, what, panelId, ready, children }: {
		id: OperationsCapability;
		what: string;
		panelId: string;
		ready: boolean;
		children: ReactNode;
	},
) {
	const unread = useRoomsState((state) => state.opsRefused[id] != null);
	useEffect(() => {
		prefetch(() => loadOpsPane(id));
	}, [id]);
	return (
		<div id={panelId} className="ops-panel card-plane">
			<ErrorBoundary part={`${what} pane`}>
				{!ready && unread
					? <OpsUnread cap={id} what={what} />
					: (
						<DeferredSurface what={what} layout="pane" waiting={!ready}>
							{children}
						</DeferredSurface>
					)}
			</ErrorBoundary>
		</div>
	);
}

/** A pane this tab cannot open: what each capability behind it would give,
 * and the one route to the capability set, standing where the pane will. A
 * pane filled by two capabilities names both, because taking either opens the
 * address and the second is what makes it act, and it names them in the same
 * shape one capability gets rather than shrinking both into a caption. A page
 * under a pane names only the one it needs. */
function GateCard({ pane, caps = pane.caps, canEdit }: {
	pane: OpsPaneFace;
	caps?: readonly OperationsCapability[];
	canEdit: boolean;
}) {
	const browser = useRoomsBrowser();
	const single = caps.length === 1 ? OPS_CATALOG[caps[0]] : null;
	return (
		<section className="ops-gate ops-card card-plane" data-arrival="fade" id={`opsGate-${pane.path}`}>
			<h2>{single?.label ?? pane.label}</h2>
			{single !== null
				? (
					<>
						<p className="guidance">{single.lead}</p>
						<p className="hint guidance">{opsMintedWithFlag(single.flag)}</p>
					</>
				)
				: caps.map((cap) => (
					<div className="ops-gate-cap" key={cap}>
						<h3>{OPS_CATALOG[cap].label}</h3>
						<p className="guidance">{OPS_CATALOG[cap].lead}</p>
						<p className="hint guidance">{opsMintedWithFlag(OPS_CATALOG[cap].flag)}</p>
					</div>
				))}
			{canEdit
				? (
					<div className="actions">
						<Button
							id={`opsGateTake-${pane.path}`}
							onClick={() => {
								browser.setSettingsTab("holdings");
								browser.openSettings();
							}}
						>
							{opsEditCapabilitySet}
						</Button>
					</div>
				)
				: <p className="hint guidance">{opsNeedsAdmin}</p>}
		</section>
	);
}

/** Operations panes are real addresses, so their chooser is navigation rather
 * than a segmented tab control. The grid keeps every held capability visible
 * and reflows as a whole. No label is squeezed, clipped, or hidden behind an
 * overflow menu when the server mints the complete set. */
function OpsNav(
	{ panes, selected, below, held }: {
		panes: readonly OpsPaneFace[];
		selected: OpsPaneFace | null;
		/** The address stands on a page under the selected pane. */
		below: boolean;
		held: OpsHeld;
	},
) {
	const commitments = useCommitments();
	const navigate = useNavigate();
	const prefetchPane = (pane: OpsPaneFace) => {
		prefetch(() => loadOpsPane(pane.id));
		for (const cap of paneCapsHeld(pane, held)) prefetch(() => loadOpsPane(cap));
	};
	return (
		<nav
			id="opsNav"
			className="ops-nav"
			data-arrival="rise"
			data-count={String(panes.length)}
			aria-labelledby="operationsTitle"
		>
			{panes.map((pane) => (
				<Link
					key={pane.id}
					id={`${pane.id}OpsLink`}
					className={pane === selected ? "ops-nav-item here" : "ops-nav-item"}
					to={opsAddress(pane)}
					aria-current={pane !== selected ? undefined : below ? "true" : "page"}
					onClick={(press) => {
						if (
							(pane === selected && !below) || !landsHere(press) ||
							!commitments.holds({ leaving: "page" })
						) return;
						press.preventDefault();
						commitments.request(() => navigate(opsAddress(pane)), { leaving: "page" });
					}}
					onPointerEnter={() => prefetchPane(pane)}
					onFocus={() => prefetchPane(pane)}
				>
					{pane.label}
				</Link>
			))}
		</nav>
	);
}

/** The content cell's operations surface: pane navigation when
 * more than one capability is held, then one raised card per ask or pane.
 * `segment` is the address's word for which pane, null on the index, and
 * `page` its word for a page under that pane. */
export function OpsMain({ segment, page }: { segment: string | null; page: string | null }) {
	const s = useRoomsState(useShallow((state) => ({
		opsHeld: state.opsHeld,
		listeners: state.listeners,
		diagnostics: state.diagnostics,
		irc: state.irc,
		operator: state.operator,
		peering: state.peering,
		trace: state.trace,
		trouble: state.trouble,
		convs: state.convs,
		homeDirectory: state.homeDirectory,
		opsDirs: state.opsDirs,
		dirs: state.dirs,
	})));
	const navigate = useNavigate();
	const held = s.opsHeld;
	const place = segment === null ? null : opsPlaceOf(segment, page);
	const pane = place?.pane ?? null;
	const under = place?.page;
	const paneHeld = pane !== null && paneCapsHeld(pane, held).length > 0;
	const open = under === undefined ? paneHeld : held[under.cap];
	const heldPanes = OPS_PANES.filter((face) => paneCapsHeld(face, held).length > 0);
	const canEdit = useSessionPermission("useOperations");

	return (
		<section className="ops-main" data-arrival="fade" id="opsPage" aria-label={operationsTitle}>
			{heldPanes.length > 1 && (
				<OpsNav panes={heldPanes} selected={paneHeld ? pane : null} below={under !== undefined} held={held} />
			)}
			<div className="ops-page-body">
				{segment !== null && pane === null && (
					<section className="ops-card card-plane ops-gate" data-arrival="fade" id="opsNotFound">
						<h2>{opsNotFoundTitle}</h2>
						<p>{opsNotFoundSaid(page === null ? segment : `${segment}/${page}`)}</p>
						{
							/* Named the way the chooser names them, and each name is the way
							   there. Listing the address segments themselves would ask a reader
							   who had just mistyped one to read four more and retype the
							   right one. */
						}
						<p className="hint">
							{opsPanesSentence(
								OPS_PANES.map((face) => <Link key={face.id} to={opsAddress(face)}>{face.label}</Link>),
							)}
						</p>
						<div className="actions">
							<Button
								variant="quiet"
								onClick={() =>
									navigate("/ops", { replace: true })}
							>
								{opsIndex}
							</Button>
						</div>
					</section>
				)}
				{segment === null && heldPanes.length === 0 && (
					<>
						<p className="lead guidance" data-arrival="fade">{opsNothingHeld}</p>
						{OPS_PANES.map((face) => <GateCard key={face.id} pane={face} canEdit={canEdit} />)}
					</>
				)}
				{pane !== null && !open && <GateCard pane={pane} caps={under && [under.cap]} canEdit={canEdit} />}
				{open && pane?.id === "listeners" && (
					<HeldPane
						id="listeners"
						what={opsListenersLoading}
						panelId="listenersOpsPanel"
						ready={s.listeners !== null}
					>
						<ListenersPane rows={s.listeners} />
					</HeldPane>
				)}
				{open && pane?.id === "operator" && (
					<div id="operatorOpsPanel" className="ops-panel card-plane" data-arrival="fade">
						<OperatorPane
							page={under}
							operatorHeld={held.operator}
							operator={s.operator}
							inspectHeld={held.diagnostics}
							rows={s.diagnostics}
							trouble={s.trouble}
						/>
					</div>
				)}
				{open && pane?.id === "irc" && (
					<HeldPane id="irc" what={opsIrcBridgesWhat} panelId="ircOpsPanel" ready={s.irc !== null}>
						<GatewayPane state={s.irc} />
					</HeldPane>
				)}
				{open && pane?.id === "peering" && (
					<HeldPane
						id="peering"
						what={opsPeeredRoomsLoading}
						panelId="peeringOpsPanel"
						ready={s.peering !== null}
					>
						<PeeringPane
							state={s.peering}
							sources={peeringSourcesOf(s.convs, s.opsDirs.peering ?? null, s.homeDirectory, s.dirs)}
						/>
					</HeldPane>
				)}
				{open && pane?.id === "trace" && (
					<HeldPane
						id="trace"
						what={opsVisualizerStatusLoading}
						panelId="traceOpsPanel"
						ready={s.trace !== null}
					>
						<TracePane state={s.trace} />
					</HeldPane>
				)}
			</div>
		</section>
	);
}
