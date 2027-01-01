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
// `Layout` puts in the content cell, loaded when the address stands in /ops.

import { type ReactNode, useEffect, useLayoutEffect, useRef } from "react";
import {
	opsEditCapabilitySet,
	opsIndex,
	opsIrcBridgesWhat,
	opsListenersLoading,
	opsMintedWithFlag,
	opsNeedsAdmin,
	opsNotFoundSaid,
	opsNotFoundTitle,
	opsNothingHeld,
	opsPagesLabel,
	opsPagesSaid,
	opsPanePart,
	opsPeeredRoomsLoading,
	opsVisualizerStatusLoading,
} from "../../../lib/text/ops.ts";
import { Link, useNavigate } from "react-router";
import { useShallow } from "zustand/react/shallow";
import { useAppActs } from "../state/app_acts.ts";
import { useRoomsState, useSessionPermission } from "../state/use_state.ts";
import { Button } from "../controls/Button.tsx";
import type { OperationsCapability } from "../../../lib/generated/application_data.ts";
import { OpsUnread } from "./Head.tsx";
import { operationsTitle } from "../../../lib/text/settings.ts";
import { arriving, type Kept, kept, prefetch } from "../behavior/lazy.ts";
import { loadDiagnosticsPane, loadOperatorBody } from "./loads.ts";
import { OPS_CATALOG } from "../state/operations/catalog.ts";
export { OpsPlace } from "./Nav.tsx";
import {
	OPS_PANES,
	opsAddress,
	type OpsPaneFace,
	opsPlaceOf,
	paneCapsHeld,
	paneForCap,
	panesHeld,
} from "../state/operations/panes.ts";
import { OperatorPane } from "./OperatorPane.tsx";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { DeferredSurface } from "../controls/Loading.tsx";

const loadTracePane = kept(() => import("./Trace.tsx"));
const loadPeeringPane = kept(() => import("./Peering.tsx"));
const loadIrcPane = kept(() => import("./Gateway.tsx"));
const loadListenersPane = kept(() => import("./Listeners.tsx"));

/** The chunk that draws one capability's pane. */
const PANE_LOADS: Record<OperationsCapability, Kept<unknown>> = {
	listeners: loadListenersPane,
	irc: loadIrcPane,
	peering: loadPeeringPane,
	trace: loadTracePane,
	operator: loadOperatorBody,
	diagnostics: loadDiagnosticsPane,
};

const ListenersPane = arriving(loadListenersPane, (module) => module.ListenersPane);
const GatewayPane = arriving(loadIrcPane, (module) => module.GatewayPane);
const PeeringPane = arriving(loadPeeringPane, (module) => module.PeeringPane);
const TracePane = arriving(loadTracePane, (module) => module.TracePane);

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
		prefetch(PANE_LOADS[id]);
	}, [id]);
	return (
		<div id={panelId} className="card-plane">
			<ErrorBoundary part={opsPanePart(paneForCap(id).label)}>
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
 * shape one capability gets rather than shrinking both into a caption. */
function GateCard({ pane, canEdit }: {
	pane: OpsPaneFace;
	canEdit: boolean;
}) {
	const app = useAppActs();
	const { caps } = pane;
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
								app.setSettingsTab("holdings");
								app.openSettings();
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

/** The content cell's operations surface: one raised card per ask, or the pane
 * the address names. The topbar holds the way between panes (`OpsPlace`).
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
	})));
	const navigate = useNavigate();
	const held = s.opsHeld;
	const place = segment === null ? null : opsPlaceOf(segment, page);
	const pane = place?.pane ?? null;
	const under = place?.page;
	const open = pane !== null && paneCapsHeld(pane, held).length > 0;
	const nothingHeld = panesHeld(held).length === 0;
	const canEdit = useSessionPermission("useOperations");
	// One element scrolls every pane, so each address starts it at its own top.
	const surface = useRef<HTMLElement>(null);
	useLayoutEffect(() => {
		if (surface.current) surface.current.scrollTop = 0;
	}, [segment, page]);

	return (
		<section ref={surface} className="ops-main" data-arrival="fade" id="opsPage" aria-label={operationsTitle}>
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
						<p className="hint">{opsPagesSaid}</p>
						<nav className="actions" aria-label={opsPagesLabel}>
							{OPS_PANES.map((face) => <Link key={face.id} to={opsAddress(face)}>{face.label}</Link>)}
						</nav>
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
				{segment === null && nothingHeld && (
					<>
						<p className="lead guidance" data-arrival="fade">{opsNothingHeld}</p>
						{OPS_PANES.map((face) => <GateCard key={face.id} pane={face} canEdit={canEdit} />)}
					</>
				)}
				{pane !== null && !open && <GateCard pane={pane} canEdit={canEdit} />}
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
					<div
						id="operatorOpsPanel"
						className="card-plane"
						data-arrival="fade"
						// Each page under the pane comes in as a page of its own.
						key={under?.path ?? "lists"}
					>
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
						<PeeringPane state={s.peering} />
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
