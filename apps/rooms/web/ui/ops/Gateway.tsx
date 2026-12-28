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
import { asking as askingFor } from "../../../lib/text/operator.ts";
import { BridgeFormView } from "../cards/BridgeFormView.tsx";
import { useLeavePage } from "../commitment.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { useRoomsState } from "../hooks.ts";
import { roomAddress } from "../route_address.ts";
import type { BridgeForm } from "../../../lib/bridge/form.ts";
import type { BridgeGateway, GatewayConnection, GatewayLease } from "../../../lib/bridge/gateway.ts";
import { OpsHead } from "./Head.tsx";
import { SectionTitle } from "./Section.tsx";
import { gatewayCloseRefused, gatewayRemoveRefused } from "../../../lib/text/controls.ts";
import { useAskedAction } from "../late_refusal.ts";
import {
	gatewayAddLease,
	gatewayClose,
	gatewayCloseAsk,
	gatewayCloseLabel,
	gatewayDeleteSavedSay,
	gatewayDeleteWithLeasesSay,
	gatewayKeep,
	gatewayNoLeases,
	gatewayNoneYet,
	gatewayOpened,
	gatewayOpenOneBelow,
	gatewayOpenRoom,
	gatewayPrimaryOnly,
	gatewayRemoveLeaseSay,
} from "../../../lib/text/ops.ts";

/** How often a pending connection is asked about, and the most a refusing
 * gateway slows that to. */
const WATCH_MS = 3_000;
const WATCH_MOST_MS = 30_000;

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
	/** The connections held when the form last opened one, until the new one
	 * is drawn. */
	const [before, setBefore] = useState<ReadonlySet<string> | null>(null);
	/** The connection the form opened. The answer under the form stands until
	 * something is added to it or it goes. */
	const [fresh, setFresh] = useState<string | null>(null);
	useEffect(() => {
		const rows = state?.connections ?? [];
		if (before !== null) {
			const row = rows.find((row) => !before.has(row.id));
			if (row == null) return;
			setBefore(null);
			setFresh(row.id);
		} else if (fresh !== null && rows.find((row) => row.id === fresh)?.leases.length !== 0) setFresh(null);
	}, [state, before, fresh]);
	const opened = fresh !== null;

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
		<div className="ops-pane">
			<OpsHead cap="irc">{state.description}</OpsHead>

			<section className="ops-section" aria-labelledby="gatewayConnectionsTitle">
				<SectionTitle id="gatewayConnectionsTitle" count={state.connections.length}>
					{capitalize(state.connectionNounPlural)}
				</SectionTitle>
				{state.connections.length === 0
					? (
						<div className="irc-connections-empty well">
							<p className="empty">{gatewayNoneYet(state.connectionNounPlural)}</p>
							<p className="hint guidance">{gatewayOpenOneBelow(state.leaseNoun)}</p>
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

			<section className="ops-section" aria-labelledby="gatewayNewTitle">
				<SectionTitle id="gatewayNewTitle">{state.connectionForm.title}</SectionTitle>
				<div className="well">
					<BridgeFormView
						form={state.connectionForm}
						idPrefix="gatewayConnection"
						connected
						resetOnDone
						layout="grid"
						onAct={(action, answers, secrets) =>
							primaryOnly(state.connectionForm, action, async () => {
								const held = new Set(state.connections.map((row) => row.id));
								setBefore(null);
								setFresh(null);
								const why = await session.openBridgeConnection({ ...answers, ...secrets });
								if (why === "") setBefore(held);
								return why;
							})}
					/>
					{opened && <Said kind="success">{gatewayOpened(state.connectionNoun, state.leaseNoun)}</Said>}
				</div>
			</section>
		</div>
	);
}

/** One connection, its leases, and the acts that end either. */
function Connection({ gateway, connection }: { gateway: BridgeGateway; connection: GatewayConnection }) {
	const session = useRoomsSession();
	const { asking, ask, act: close, question } = useAskedAction(
		() => session.closeBridgeConnection(connection.id),
		(why) => gatewayCloseRefused(connection.title, why),
	);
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
								{index > 0 && <span aria-hidden="true">·</span>}
								<span>{fact.value}</span>
							</Fragment>
						))}
					</p>
				</div>
				<span className="irc-connection-status" data-tone={connection.status.tone}>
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
					<label
						htmlFor={gateway.leaseForm.fields.slice(0, 1).map((field) =>
							`gatewayLease-${connection.id}-${field.id}`
						)[0]}
					>
						{gatewayAddLease(gateway.leaseNoun)}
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
								connection.title,
								gateway.connectionNoun,
								connection.leases.length,
								connection.leases.length === 1 ? gateway.leaseNoun : gateway.leaseNounPlural,
							)}
						keep={gatewayKeep(gateway.connectionNoun)}
						commit={gatewayClose(gateway.connectionNoun)}
						{...question}
					/>
				)
				: (
					<div className="irc-connection-actions">
						<Button
							id={`gatewayClose-${connection.id}`}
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
	const leavePage = useLeavePage();
	// The gateway's rooms live on the directory the gateway was minted on.
	const bridged = useRoomsState((current) => current.opsDirs.irc ?? null);
	const homeDirectory = useRoomsState((current) => current.homeDirectory);
	const { asking, ask, act: remove, question } = useAskedAction(
		() => session.removeBridgeLease(connection.id, lease.id),
		(why) => gatewayRemoveRefused(lease.title, connection.title, why),
	);
	const openRoom = () => {
		const { roomName } = lease;
		if (bridged === null || roomName === null) return;
		leavePage(() => {
			session.pickRoom(bridged, roomName);
			// The router's own rule: an address names its directory unless it is home.
			return navigate(
				roomAddress(roomName, bridged === homeDirectory ? {} : { directory: session.dirAddress(bridged) }),
			);
		});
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
						{...question}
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
							id={`gatewayRemove-${connection.id}-${lease.id}`}
							variant="quiet"
							disabled={closing}
							onClick={() => ask(true)}
						>
							{askingFor(gateway.leaseRemoval.label)}
						</Button>
					</div>
				)}
			{problem !== "" && <Said kind="failure">{problem}</Said>}
		</li>
	);
}
