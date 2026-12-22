import { deploymentLead } from "../../../lib/text/deployment.ts";
import { useEffect, useState } from "react";
import { useLocation } from "react-router";
import { Button } from "../Button.tsx";
import { Said } from "../Said.tsx";
import { useRoomsSession } from "../controller/session.ts";
import type { OperatorCategory } from "../../../lib/room/client.ts";
import type { RoomsOperatorState, StewardshipView } from "./capabilities.ts";
import type { OperatorResetScope } from "../../../lib/operator.ts";
import { DeploymentStanding } from "./deployment/Standing.tsx";
import { OpsHead } from "./Head.tsx";
import { DEPLOYMENT_PAGE, paneForCap } from "./panes.ts";
import { OpsDoor } from "./Subpage.tsx";
import { OperatorReferences, referencesFilterKey } from "./OperatorReferences.tsx";
import { useOperatorActs } from "./operator_acts.tsx";
import { SectionTitle } from "./Section.tsx";
import { OperatorSearch } from "./OperatorSearch.tsx";
import { loadDeployment } from "../chunks.ts";
import { OperatorForgetRooms } from "./OperatorForgetRooms.tsx";
import { OperatorSweep } from "./OperatorSweep.tsx";
import { OperatorActivityProvider, useOperatorActivity } from "./operator_activity.tsx";
import { OperatorRoomLinksCard } from "./OperatorRoomLinks.tsx";
import { useOpenModal } from "../modal.ts";
import {
	operatorBridgedPart,
	operatorDisconnectAsk,
	operatorLead,
	operatorLinkRemove,
	operatorLinkRemoveEffect,
	operatorLinksEmpty,
	operatorLinksLead,
	operatorLinksSweepEffect,
	operatorLinksSweepSubject,
	operatorLinksTitle,
	operatorLoadMore,
	operatorManagerPart,
	operatorModerationEmpty,
	operatorModerationLead,
	operatorModerationTitle,
	operatorModeratorPart,
	operatorNamesEmpty,
	operatorNamesLead,
	operatorNamesSweepEffect,
	operatorNamesSweepSubject,
	operatorNamesTitle,
	operatorNickRemove,
	operatorNickRemoveEffect,
	operatorNoLinks,
	operatorPrivateRoom,
	operatorProofAuthenticated,
	operatorProofBridge,
	operatorProofSession,
	operatorRemoveAsk,
	type OperatorReset,
	operatorResetAll,
	operatorResetLead,
	operatorResetLinks,
	operatorResetRegistrations,
	operatorResetRooms,
	operatorResetRuntime,
	operatorResetSessions,
	operatorResetTitle,
	operatorRoomFrom,
	operatorRoomKind,
	operatorRoomLinksOpen,
	operatorRoomRemoveAct,
	operatorRoomRetains,
	operatorRoomsEmpty,
	operatorRoomsLead,
	operatorRoomsSweepEffect,
	operatorRoomsSweepSubject,
	operatorRoomsTitle,
	operatorRoomWith,
	operatorSessionDisconnect,
	operatorSessionDisconnectEffect,
	operatorSessionsEmpty,
	operatorSessionsLead,
	operatorSessionsSweepEffect,
	operatorSessionsSweepSubject,
	operatorSessionsTitle,
	operatorSweepDisconnect,
	operatorSweepDisconnected,
	operatorSweepRemove,
	operatorSweepRemoved,
	operatorSweepRevoke,
	operatorSweepRevoked,
	operatorTroubleClear,
	operatorTroubleClearAsk,
	operatorTroubleClearEffect,
	operatorTroubleEmpty,
	operatorTroubleLead,
	operatorTroubleTitle,
	operatorUnnamedPeer,
	operatorUnnamedPrivateRoom,
	operatorYours,
} from "../../../lib/text/operator.ts";

const OPERATOR_RESETS: readonly ({ scope: OperatorResetScope } & OperatorReset)[] = [
	{ scope: "links", ...operatorResetLinks },
	{ scope: "registrations", ...operatorResetRegistrations },
	{ scope: "sessions", ...operatorResetSessions },
	{ scope: "rooms", ...operatorResetRooms },
	{ scope: "runtime", ...operatorResetRuntime },
	{ scope: "all", ...operatorResetAll },
];

/** What a room row is, and how its origin is known.
 *
 * These are two facts, and one of them is about trust: an authenticated origin
 * proved the publisher's durable identity, while a session origin proved only
 * which connection carried it. They were drawn as `kind · proof`, two bare
 * words either side of a middot, which for a local room read "local · local"
 * and said nothing twice.
 *
 * A local room's origin is forced to `local` by the server, so it restates the
 * kind and is left out rather than drawn as a second chip saying the same
 * word. */
const ROOM_PROOF_FACE: Readonly<Record<string, { label: string; tone?: "quiet" | "warn" }>> = {
	authenticated: { label: operatorProofAuthenticated },
	session: { label: operatorProofSession, tone: "warn" },
	bridge: { label: operatorProofBridge, tone: "quiet" },
};

export function OperatorBody({ state }: { state: RoomsOperatorState | null }) {
	return (
		<OperatorActivityProvider>
			<OperatorPaneContent key={state?.selection} state={state} />
		</OperatorActivityProvider>
	);
}

function OperatorPaneContent({ state }: { state: RoomsOperatorState | null }) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const acts = useOperatorActs(state?.selection);
	const [typedSearch, setTypedSearch] = useState(state?.search ?? "");
	const [searchBusy, setSearchBusy] = useState(false);
	const location = useLocation();
	const openModalFrom = useOpenModal();
	// The room whose links card is up, with the row it last drew, so a closing
	// card keeps its subject while it leaves. The live row is read from the
	// state on every draw, so the card shows a link as it is issued, and a room
	// that leaves the list while its card is up closes the card for good.
	const [card, setCard] = useState<{ row: StewardshipView; open: boolean } | null>(null);
	const cardLive = card === null ? null : state?.stewardships.find((row) => row.name === card.row.name) ?? null;
	useEffect(() => {
		if (state == null) return;
		const id = location.hash.startsWith("#") ? location.hash.slice(1) : "";
		if (id !== "") document.getElementById(id)?.scrollIntoView({ block: "start" });
	}, [location.hash, state]);
	useEffect(() => {
		if (card?.open && cardLive === null) setCard({ row: card.row, open: false });
	}, [card, cardLive]);
	if (state == null) return null;
	const scopeReady = typedSearch === state.search && !searchBusy && !acts.busy(referencesFilterKey);
	const more = (category: OperatorCategory) =>
		state.next[category] != null && (
			<div>
				<div className="actions">
					<Button
						variant="quiet"
						busy={acts.busy(`more:${category}`)}
						disabled={activity.sweeping}
						onClick={() => acts.run(`more:${category}`, () => session.loadMoreOperator(category))}
					>
						{operatorLoadMore}
					</Button>
				</div>
				{acts.why[`more:${category}`] != null && <Said kind="failure">{acts.why[`more:${category}`]}</Said>}
			</div>
		);
	return (
		<div className="ops-pane">
			<OpsHead cap="operator" held={activity.sweeping}>
				{operatorLead}
			</OpsHead>
			<OpsDoor
				pane={paneForCap("operator")}
				page={DEPLOYMENT_PAGE}
				icon="wrench"
				lead={deploymentLead}
				standing={<DeploymentStanding selection={state.selection} />}
				load={loadDeployment}
			/>
			<OperatorSearch
				key={state.selection}
				selection={state.selection}
				search={state.search}
				referenceKind={state.referenceKind}
				typed={typedSearch}
				setTyped={setTypedSearch}
				busy={searchBusy}
				setBusy={setSearchBusy}
			/>
			<section className="ops-section" id="operatorRoomLinks">
				<SectionTitle count={state.totals.links}>{operatorLinksTitle}</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{operatorLinksLead}</p>
					{state.links.length === 0 ? <p className="empty">{operatorLinksEmpty}</p> : (
						<ul className="entries">
							{state.links.map((row) => {
								const key = `link:${row.name}`;
								return (
									<li className="entry" key={row.name}>
										<div className="entry-head" data-one-line>
											<span className="entry-name">{row.label || operatorPrivateRoom}</span>
											<span className="tag" data-tone="quiet">{row.visibility}</span>
											<div className="actions">
												{acts.asker(key, operatorRemoveAsk)}
											</div>
										</div>
										{acts.confirm(
											key,
											operatorLinkRemoveEffect,
											operatorLinkRemove,
											() => session.revokeRoomLink(row.name),
											row.label || operatorPrivateRoom,
										)}
										{acts.why[key] != null && <Said kind="failure">{acts.why[key]}</Said>}
									</li>
								);
							})}
						</ul>
					)}
					{more("links")}
					<OperatorSweep
						scopeReady={scopeReady}
						category="links"
						act={operatorSweepRevoke}
						past={operatorSweepRevoked}
						subject={operatorLinksSweepSubject}
						effect={operatorLinksSweepEffect}
						inventory={state}
					/>
				</div>
			</section>
			<section className="ops-section" id="operatorNames">
				<SectionTitle count={state.totals.registrations}>{operatorNamesTitle}</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{operatorNamesLead}</p>
					{state.registrations.length === 0
						? <p className="empty">{operatorNamesEmpty}</p>
						: (
							<ul className="entries">
								{state.registrations.map((row) => {
									const key = `nick:${row.sessionId}:${row.nick}`;
									return (
										<li className="entry" key={key}>
											<div className="entry-head" data-one-line>
												<span className="entry-name">{row.nick}</span>
												<span className="entry-meta">{row.sessionId.slice(0, 8)}</span>
												{
													/* The answer to "which session is that": when the
												    holder is the very connection this operator view
												    reads the directory through, say so, because a
												    holder the sessions list hid read as a leak. */
												}
												{row.you && (
													<span className="tag" data-tone="quiet">{operatorYours}</span>
												)}
												{
													/* No remove on your own name: the server refuses it,
												    and a control that can only refuse is not offered. */
												}
												<div className="actions">
													{!row.you && acts.asker(key, operatorRemoveAsk)}
												</div>
											</div>
											{acts.confirm(
												key,
												operatorNickRemoveEffect,
												operatorNickRemove,
												() => session.revokeNick(row.nick, row.sessionId),
												row.nick,
											)}
											{acts.why[key] != null && <Said kind="failure">{acts.why[key]}</Said>}
										</li>
									);
								})}
							</ul>
						)}
					{more("registrations")}
					<OperatorSweep
						scopeReady={scopeReady}
						category="registrations"
						act={operatorSweepRemove}
						past={operatorSweepRemoved}
						subject={operatorNamesSweepSubject}
						effect={operatorNamesSweepEffect}
						inventory={state}
					/>
				</div>
			</section>
			<section className="ops-section" id="operatorSessions">
				<SectionTitle count={state.totals.sessions}>{operatorSessionsTitle}</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{operatorSessionsLead}</p>
					{state.sessions.length === 0
						? <p className="empty">{operatorSessionsEmpty}</p>
						: (
							<ul className="entries">
								{state.sessions.map((row) => {
									const key = `session:${row.id}`;
									return (
										<li className="entry" key={row.id}>
											<div className="entry-head" data-one-line>
												<span className="entry-name">{row.nick || operatorUnnamedPeer}</span>
												<span className="tag" data-tone="quiet">{row.transport}</span>
												{
													/* The same eight characters, in the same clothes, as the
												    name rows above: it is what ties a registered nickname
												    to the connection holding it. */
												}
												<span className="entry-meta">{row.id.slice(0, 8)}</span>
												{row.you && (
													<span className="tag" data-tone="quiet">{operatorYours}</span>
												)}
												{
													/* No disconnect on your own connection: the server
												    refuses it, and a control that can only refuse is
												    not offered. */
												}
												<div className="actions">
													{!row.you && acts.asker(key, operatorDisconnectAsk)}
												</div>
											</div>
											{acts.confirm(
												key,
												operatorSessionDisconnectEffect,
												operatorSessionDisconnect,
												() => session.disconnectSession(row.id),
											)}
											{acts.why[key] != null && <Said kind="failure">{acts.why[key]}</Said>}
										</li>
									);
								})}
							</ul>
						)}
					{more("sessions")}
					<OperatorSweep
						scopeReady={scopeReady}
						category="sessions"
						act={operatorSweepDisconnect}
						past={operatorSweepDisconnected}
						subject={operatorSessionsSweepSubject}
						effect={operatorSessionsSweepEffect}
						inventory={state}
					/>
				</div>
			</section>
			<section className="ops-section" id="operatorRooms">
				<SectionTitle count={state.totals.rooms}>{operatorRoomsTitle}</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{operatorRoomsLead}</p>
					{state.rooms.length === 0 ? <p className="empty">{operatorRoomsEmpty}</p> : (
						<ul className="entries">
							{state.rooms.map((row) => {
								const key = `room:${row.id}`;
								const proof = ROOM_PROOF_FACE[row.proof];
								const { action, effect } = operatorRoomRemoveAct(row.kind);
								return (
									<li className="entry" key={row.id} data-kind={row.kind}>
										<div className="entry-head" data-one-line>
											<span className="entry-name">
												{row.name || operatorUnnamedPrivateRoom}
											</span>
											<span className="tag" data-tone="quiet">
												{operatorRoomKind[row.kind] ?? row.kind}
											</span>
											{proof != null && (
												<span className="tag" data-tone={proof.tone}>{proof.label}</span>
											)}
											<div className="actions">
												{acts.asker(key, action + "…")}
											</div>
										</div>
										{row.origin !== "" && (
											<p className="entry-meta">{operatorRoomFrom(row.origin)}</p>
										)}
										{row.retainedCapabilities !== null && (
											<p className="entry-meta">
												{operatorRoomRetains(row.retainedCapabilities)}
											</p>
										)}
										{row.members.length > 0 && (
											<p className="entry-meta">{operatorRoomWith(row.members)}</p>
										)}
										{acts.confirm(
											key,
											effect,
											action,
											() => session.removeOperatorRoom(row.id),
											row.name || operatorUnnamedPrivateRoom,
										)}
										{acts.why[key] != null && <Said kind="failure">{acts.why[key]}</Said>}
									</li>
								);
							})}
						</ul>
					)}
					{more("rooms")}
					<OperatorSweep
						scopeReady={scopeReady}
						category="rooms"
						act={operatorSweepRemove}
						past={operatorSweepRemoved}
						subject={operatorRoomsSweepSubject}
						effect={operatorRoomsSweepEffect}
						inventory={state}
					/>
				</div>
			</section>
			<OperatorReferences
				scopeReady={scopeReady}
				inventory={state}
				// Use the pane's own acts, as every other press here does: this marks
				// the filter busy and keeps the refusal. The
				// bare call beside it drew nothing and said nothing, while the
				// search box above ran the same verb with a wait, an answer, and a
				// guard against a stale one landing late.
				onFilter={(kind) =>
					acts.run(referencesFilterKey, () => session.searchOperator(state.selection, "", kind))}
				acts={acts}
				more={more("references")}
			/>
			<section className="ops-section" id="operatorRoomModeration">
				<SectionTitle
					id="roomModerationTitle"
					count={state.totals.stewardships}
				>
					{operatorModerationTitle}
				</SectionTitle>
				<div className="group well" id="roomModerationCapabilities">
					<p className="hint guidance">{operatorModerationLead}</p>
					{state.stewardships.length === 0
						? <p className="empty">{operatorModerationEmpty}</p>
						: (
							<ul className="entries">
								{state.stewardships.map((row) => (
									<li className="entry" key={row.name} data-room={row.name}>
										<div className="entry-head" data-one-line>
											<span className="entry-name">{row.label || operatorPrivateRoom}</span>
											<span className="tag" data-tone="quiet">{row.visibility}</span>
											{row.bridged && (
												<span className="tag" data-tone="quiet">{operatorBridgedPart}</span>
											)}
											{row.managerLink !== null && (
												<span className="tag">{operatorManagerPart}</span>
											)}
											{row.stewardLink !== null && (
												<span className="tag">{operatorModeratorPart}</span>
											)}
											{row.managerLink === null && row.stewardLink === null && (
												<span className="entry-meta">{operatorNoLinks}</span>
											)}
											<div className="actions">
												<Button
													variant="quiet"
													onClick={(event) =>
														openModalFrom(event.currentTarget, () =>
															setCard({ row, open: true }))}
												>
													{operatorRoomLinksOpen}
												</Button>
											</div>
										</div>
									</li>
								))}
							</ul>
						)}
					{more("stewardships")}
					{scopeReady && (
						<OperatorForgetRooms
							key={JSON.stringify([state.search, state.referenceKind])}
							inventory={state}
						/>
					)}
				</div>
				{card !== null && (
					<OperatorRoomLinksCard
						row={cardLive ?? card.row}
						open={card.open && cardLive !== null}
						onClose={() => setCard({ row: card.row, open: false })}
						acts={acts}
					/>
				)}
			</section>
			<section className="ops-section" id="operatorTrouble">
				<SectionTitle count={state.totals.trouble}>
					{operatorTroubleTitle}
				</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{operatorTroubleLead}</p>
					{state.trouble.length === 0 ? <p className="empty">{operatorTroubleEmpty}</p> : (
						<>
							<ul className="ops-trouble">
								{state.trouble.map((row, at) => (
									<li key={`${row.source}:${row.reason}:${at}`}>
										<span className="ops-kind">{row.source}</span>
										<span className="entry-meta ops-note">{row.reason}</span>
										{row.count > 1 && <span className="ops-trouble-count">×{row.count}</span>}
									</li>
								))}
							</ul>
							<div className="actions">
								{acts.asker("trouble:all", operatorTroubleClearAsk)}
							</div>
							{acts.confirm(
								"trouble:all",
								operatorTroubleClearEffect,
								operatorTroubleClear,
								() => session.clearOperatorTrouble(),
							)}
							{acts.why["trouble:all"] != null && <Said kind="failure">{acts.why["trouble:all"]}</Said>}
						</>
					)}
					{more("trouble")}
				</div>
			</section>
			<section className="ops-section" id="operatorReset">
				<SectionTitle>{operatorResetTitle}</SectionTitle>
				<div className="group well">
					<p className="hint guidance">{operatorResetLead}</p>
					<ul className="entries ops-two-up">
						{OPERATOR_RESETS.map(({ scope, subject, act, label, effect }) => {
							const key = `reset:${scope}`;
							return (
								<li className="entry" key={scope}>
									<div className="entry-head">
										<span className="entry-name">{subject}</span>
										<div className="actions">
											{acts.asker(key, act + "…", label + "…")}
										</div>
									</div>
									{acts.confirm(
										key,
										effect,
										label,
										() => session.resetOperatorScope(scope),
									)}
									{acts.why[key] != null && <Said kind="failure">{acts.why[key]}</Said>}
								</li>
							);
						})}
					</ul>
				</div>
			</section>
		</div>
	);
}
