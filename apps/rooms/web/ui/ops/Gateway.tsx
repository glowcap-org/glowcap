// A bridge gateway and the connections and leases beneath it.
//
// The bridge describes its gateway (the words, the connection form, the lease
// form, and the connections it holds with their leases) and this draws it.
// Nothing here knows IRC. It knows a gateway. IRC is the one bridge that fills
// it, so the words below read as IRC's.

import { Fragment, useEffect, useRef, useState } from "react";
import { useNavigate } from "react-router";
import { Button } from "../Button.tsx";
import { Confirm } from "../Confirm.tsx";
import { Said } from "../Said.tsx";
import { BridgeFormView } from "../cards/BridgeFormView.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsState } from "../hooks.ts";
import { roomAddress } from "../route_address.ts";
import type { BridgeForm } from "../../../lib/bridge/form.ts";
import type { BridgeGateway, GatewayConnection, GatewayLease, GatewayStatus } from "../../../lib/bridge/gateway.ts";
import { OpsHead } from "./Head.tsx";
import { SectionTitle } from "./Section.tsx";
import { gatewayCloseRefused, gatewayRemoveRefused } from "../../../lib/text/controls.ts";
import { useAsyncAction } from "../async_action.ts";
import { useLateRefusal } from "../late_refusal.ts";
import {
	gatewayClose,
	gatewayCloseAsk,
	gatewayCloseLabel,
	gatewayDeleteSavedSay,
	gatewayDeleteWithLeasesSay,
	gatewayKeep,
	gatewayNoLeases,
	gatewayNoneYet,
	gatewayOpenOneBelow,
	gatewayOpenRoom,
	gatewayPrimaryOnly,
	gatewayRemoveLeaseSay,
} from "../../../lib/text/ops.ts";

/** How often a pending connection is asked about, and the most a refusing
 * gateway slows that to. */
const WATCH_MS = 3_000;
const WATCH_MOST_MS = 30_000;

/** Map a bridge's link tone onto the status styles the pane already ships. */
function toneClass(status: GatewayStatus): string {
	switch (status.tone) {
		case "ok":
			return "status-up";
		case "pending":
			return "status-connecting";
		case "failed":
			return "status-backoff";
		default:
			return "status-dormant";
	}
}

function capitalize(word: string): string {
	return word.length === 0 ? word : word[0].toUpperCase() + word.slice(1);
}

/** Send only the form's primary action to the gateway. The wire knows two
 * verbs (open a connection, add a lease) and both belong to the primary. A
 * bridge declaring another action gets a refusal naming the boundary rather
 * than a wrong verb dispatched with empty answers. */
function primaryOnly(form: BridgeForm, action: string, send: () => Promise<string>): Promise<string> {
	const primary = form.actions.find((candidate) => candidate.tone === "primary");
	if (primary == null || action !== primary.id) {
		return Promise.resolve(gatewayPrimaryOnly);
	}
	return send();
}

export function GatewayPane({ state }: { state: BridgeGateway | null }) {
	const session = useRoomsSession();
	const watching = state?.connections.some((row) => row.status.tone === "pending") ?? false;

	// Every answer the gateway gives, this watch's or the reader's own Refresh,
	// is a new `state`, and starts the wait over.
	const watched = useRef(false);
	useEffect(() => {
		const first = !watched.current;
		watched.current = watching;
		if (!watching) return;
		let stopped = false;
		let asking = false;
		let wait = WATCH_MS;
		let timer: ReturnType<typeof setTimeout>;
		const refresh = async () => {
			// A hidden page asks nothing, so it learns nothing about how often to ask.
			if (!document.hidden) {
				asking = true;
				try {
					await session.refreshOpsCap("irc");
				} catch {
					// The pane's head says the refusal. A gateway that keeps refusing is
					// asked less often.
					wait = Math.min(wait * 2, WATCH_MOST_MS);
				}
				asking = false;
			}
			if (!stopped) timer = setTimeout(refresh, wait);
		};
		// A reader back on the page is not held to the wait it left with.
		const shown = () => {
			if (document.hidden || asking) return;
			clearTimeout(timer);
			wait = WATCH_MS;
			void refresh();
		};
		document.addEventListener("visibilitychange", shown);
		timer = setTimeout(refresh, first ? 750 : WATCH_MS);
		return () => {
			stopped = true;
			clearTimeout(timer);
			document.removeEventListener("visibilitychange", shown);
		};
	}, [session, watching, state]);

	if (state === null) return null;

	return (
		<div className="ops-pane irc-operations">
			<OpsHead cap="irc">{state.description}</OpsHead>

			<section className="ops-section" aria-labelledby="gatewayConnectionsTitle">
				<SectionTitle id="gatewayConnectionsTitle" count={state.connections.length}>
					{capitalize(state.connectionNounPlural)}
				</SectionTitle>
				{state.connections.length === 0
					? (
						<div className="irc-connections-empty well">
							<p>{gatewayNoneYet(state.connectionNounPlural)}</p>
							<p className="hint">{gatewayOpenOneBelow(state.leaseNoun)}</p>
						</div>
					)
					: (
						<ul className="irc-connections">
							{state.connections.map((connection) => (
								<Connection key={connection.id} gateway={state} connection={connection} />
							))}
						</ul>
					)}
			</section>

			<section className="ops-section irc-new" aria-labelledby="gatewayNewTitle">
				<SectionTitle id="gatewayNewTitle">{state.connectionForm.title}</SectionTitle>
				<div className="well">
					<BridgeFormView
						form={state.connectionForm}
						idPrefix="gatewayConnection"
						connected
						resetOnDone
						layout="grid"
						onAct={(action, answers, secrets) =>
							primaryOnly(state.connectionForm, action, () =>
								session.openBridgeConnection({ ...answers, ...secrets }))}
					/>
				</div>
			</section>
		</div>
	);
}

/** One connection, its leases, and the acts that end either. */
function Connection({ gateway, connection }: { gateway: BridgeGateway; connection: GatewayConnection }) {
	const session = useRoomsSession();
	const [asking, setAsking] = useState(false);
	const close = useAsyncAction(async () => {
		const why = await session.closeBridgeConnection(connection.id);
		if (why === "") setAsking(false);
		return why;
	}, useLateRefusal((why) => gatewayCloseRefused(connection.title, why)));
	// Opening the question, or keeping what it asks about, puts away the
	// refusal the last answer met.
	const ask = (asked: boolean) => {
		close.clear();
		setAsking(asked);
	};
	return (
		<li
			className="irc-connection"
			data-network={connection.title}
		>
			<header className="irc-connection-head">
				<div>
					<h4>{connection.title}</h4>
					<p className="irc-connection-meta">
						{connection.facts.map((fact, index) => (
							<Fragment key={fact.label}>
								{index > 0 && (
									<span
										className="irc-connection-meta-sep"
										aria-hidden="true"
									>
										·
									</span>
								)}
								<span>{fact.value}</span>
							</Fragment>
						))}
					</p>
				</div>
				<span className={`irc-connection-status ${toneClass(connection.status)}`}>
					{connection.status.label}
				</span>
			</header>
			{connection.problem !== "" && <Said kind="failure">{connection.problem}</Said>}

			<div className="irc-channels">
				<div className="irc-channels-head">
					<h5>{capitalize(gateway.leaseNounPlural)}</h5>
					<span>{connection.leases.length}</span>
				</div>
				{connection.leases.length === 0
					? (
						<p className="irc-no-channels">
							{gatewayNoLeases(gateway.leaseNounPlural, gateway.connectionNoun)}
						</p>
					)
					: (
						<ul className="irc-channel-list">
							{connection.leases.map((lease) => (
								<Lease
									key={lease.id}
									gateway={gateway}
									connection={connection}
									lease={lease}
									closing={close.busy}
								/>
							))}
						</ul>
					)}
				<div className="irc-channel-add">
					<label id={`gatewayLease-${connection.id}-label`}>
						Add {gateway.leaseNoun}
					</label>
					<BridgeFormView
						form={gateway.leaseForm}
						idPrefix={`gatewayLease-${connection.id}`}
						connected={!close.busy}
						resetOnDone
						layout="row"
						onAct={(action, answers, secrets) =>
							primaryOnly(gateway.leaseForm, action, () =>
								session.addBridgeLease(connection.id, {
									...answers,
									...secrets,
								}))}
					/>
				</div>
			</div>

			{asking
				? (
					<Confirm
						label={gatewayCloseLabel(connection.title)}
						say={connection.leases.length === 0
							? gatewayDeleteSavedSay(connection.title, gateway.connectionNoun)
							: gatewayDeleteWithLeasesSay(
								gateway.connectionNoun,
								connection.leases.length,
								connection.leases.length === 1 ? gateway.leaseNoun : gateway.leaseNounPlural,
							)}
						keep={gatewayKeep(gateway.connectionNoun)}
						commit={gatewayClose(gateway.connectionNoun)}
						busy={close.busy}
						onKeep={() => ask(false)}
						onCommit={() => void close.run()}
					/>
				)
				: (
					<div className="irc-connection-actions">
						<Button
							variant="quiet"
							onClick={() => ask(true)}
						>
							{gatewayCloseAsk(gateway.connectionNoun)}
						</Button>
					</div>
				)}
			{close.why !== "" && <Said kind="failure">{close.why}</Said>}
		</li>
	);
}

function Lease(
	{ gateway, connection, lease, closing }: {
		gateway: BridgeGateway;
		connection: GatewayConnection;
		lease: GatewayLease;
		/** The connection it rides on is closing. */
		closing: boolean;
	},
) {
	const session = useRoomsSession();
	const navigate = useNavigate();
	// The gateway's rooms live on the directory the gateway was minted on.
	const bridged = useRoomsState((current) => current.opsDirs.irc ?? null);
	const homeDirectory = useRoomsState((current) => current.homeDirectory);
	const [asking, setAsking] = useState(false);
	const remove = useAsyncAction(async () => {
		const why = await session.removeBridgeLease(connection.id, lease.id);
		if (why === "") setAsking(false);
		return why;
	}, useLateRefusal((why) => gatewayRemoveRefused(lease.title, connection.title, why)));
	const ask = (asked: boolean) => {
		remove.clear();
		setAsking(asked);
	};
	const openRoom = () => {
		if (bridged === null || lease.roomName === null) return;
		session.pickRoom(bridged, lease.roomName);
		// The router's own rule: an address names its directory unless it is home.
		navigate(
			roomAddress(lease.roomName, bridged === homeDirectory ? {} : { directory: session.dirAddress(bridged) }),
		);
	};
	const problem = remove.why || lease.problem;
	return (
		<li>
			<div className="irc-channel-name">
				<strong>{lease.title}</strong>
				<span>{lease.status.label}</span>
			</div>
			{asking
				? (
					<Confirm
						label={`${gateway.leaseRemoval.label} ${lease.title}`}
						say={gatewayRemoveLeaseSay(
							gateway.leaseRemoval.label,
							lease.title,
							connection.title,
							gateway.leaseRemoval.say,
						)}
						keep={gateway.leaseRemoval.keep}
						commit={gateway.leaseRemoval.commit}
						busy={remove.busy}
						onKeep={() => ask(false)}
						onCommit={() => void remove.run()}
					/>
				)
				: (
					<div className="actions">
						{bridged !== null &&
							lease.roomName !== null && (
							<Button
								variant="quiet"
								onClick={openRoom}
							>
								{gatewayOpenRoom}
							</Button>
						)}
						<Button
							variant="quiet"
							disabled={closing}
							onClick={() => ask(true)}
						>
							{`${gateway.leaseRemoval.label}…`}
						</Button>
					</div>
				)}
			{problem !== "" && <Said kind="failure">{problem}</Said>}
		</li>
	);
}
