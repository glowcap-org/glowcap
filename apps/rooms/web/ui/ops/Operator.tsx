import { useEffect, useState } from "react";
import { Button } from "../Button.tsx";
import { useRoomsSession } from "../controller/session.ts";
import type { OperatorCategory } from "../../../lib/room/client.ts";
import type { RoomsOperatorState, StewardshipView } from "./capabilities.ts";
import type { OperatorResetScope } from "../../../lib/operator.ts";
import { DeploymentDoor } from "./DeploymentDoor.tsx";
import { OpsHead } from "./Head.tsx";
import { OperatorReferences, referencesFilterKey } from "./OperatorReferences.tsx";
import { useOperatorActs } from "./operator_acts.tsx";
import { Section } from "./Section.tsx";
import { type InventoryWords, OperatorInventory } from "./OperatorInventory.tsx";
import { TroubleList } from "./TroubleList.tsx";
import { OperatorSearch } from "./OperatorSearch.tsx";
import { OperatorForgetRooms } from "./OperatorForgetRooms.tsx";
import { OperatorActivityProvider, useOperatorActivity } from "./operator_activity.tsx";
import { OperatorRoomLinksCard } from "./OperatorRoomLinks.tsx";
import { useOpenModal } from "../modal.ts";
import {
	asking,
	askingAbout,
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
	operatorRevokeAsk,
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
	operatorSessionNamed,
	operatorSessionsEmpty,
	operatorSessionsLead,
	operatorSessionsSweepEffect,
	operatorSessionsSweepSubject,
	operatorSessionsTitle,
	operatorSweepClose,
	operatorSweepClosed,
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

const WORDS = {
	links: {
		title: operatorLinksTitle,
		lead: operatorLinksLead,
		empty: operatorLinksEmpty,
		sweep: {
			act: operatorSweepRevoke,
			past: operatorSweepRevoked,
			subject: operatorLinksSweepSubject,
			effect: operatorLinksSweepEffect,
		},
	},
	registrations: {
		title: operatorNamesTitle,
		lead: operatorNamesLead,
		empty: operatorNamesEmpty,
		sweep: {
			act: operatorSweepRemove,
			past: operatorSweepRemoved,
			subject: operatorNamesSweepSubject,
			effect: operatorNamesSweepEffect,
		},
	},
	sessions: {
		title: operatorSessionsTitle,
		lead: operatorSessionsLead,
		empty: operatorSessionsEmpty,
		sweep: {
			act: operatorSweepDisconnect,
			past: operatorSweepDisconnected,
			subject: operatorSessionsSweepSubject,
			effect: operatorSessionsSweepEffect,
		},
	},
	rooms: {
		title: operatorRoomsTitle,
		lead: operatorRoomsLead,
		empty: operatorRoomsEmpty,
		sweep: {
			act: operatorSweepClose,
			past: operatorSweepClosed,
			subject: operatorRoomsSweepSubject,
			effect: operatorRoomsSweepEffect,
		},
	},
	stewardships: { title: operatorModerationTitle, lead: operatorModerationLead, empty: operatorModerationEmpty },
	trouble: { title: operatorTroubleTitle, lead: operatorTroubleLead, empty: operatorTroubleEmpty },
} satisfies Partial<Record<OperatorCategory, InventoryWords>>;

export function OperatorBody({ state }: { state: RoomsOperatorState }) {
	return (
		<OperatorActivityProvider>
			<OperatorPaneContent key={state.selection} state={state} />
		</OperatorActivityProvider>
	);
}

function OperatorPaneContent({ state }: { state: RoomsOperatorState }) {
	const session = useRoomsSession();
	const activity = useOperatorActivity();
	const acts = useOperatorActs(state.selection);
	/** The search box shows the search these rows answer. */
	const [searchSettled, setSearchSettled] = useState(true);
	const openModalFrom = useOpenModal();
	// The room whose links card is up, with the row it last drew, so a closing
	// card keeps its subject while it leaves. The live row is read from the
	// state on every draw, so the card shows a link as it is issued, and a room
	// that leaves the list while its card is up closes the card for good.
	const [card, setCard] = useState<{ row: StewardshipView; open: boolean } | null>(null);
	const cardLive = card === null ? null : state.stewardships.find((row) => row.name === card.row.name) ?? null;
	useEffect(() => {
		if (card?.open && cardLive === null) setCard({ row: card.row, open: false });
	}, [card, cardLive]);
	// The lists follow their directory while no question stands on a row,
	// which a list read again could move off the page.
	const questioned = acts.asking || (card?.open ?? false);
	useEffect(() => questioned ? undefined : session.followOperator(), [session, questioned]);
	const scopeReady = searchSettled && !acts.busy(referencesFilterKey);
	const inventory = { state, acts, scopeReady };
	return (
		<div className="ops-pane">
			<OpsHead cap="operator" held={activity.sweeping}>
				{operatorLead}
			</OpsHead>
			<DeploymentDoor cap="operator" selection={state.selection} />
			<OperatorSearch
				selection={state.selection}
				search={state.search}
				referenceKind={state.referenceKind}
				lists={state}
				onSettled={setSearchSettled}
			/>
			<OperatorInventory id="operatorRoomLinks" category="links" words={WORDS.links} {...inventory}>
				<ul className="entries">
					{state.links.map((row) => {
						const key = `link:${row.name}`;
						const name = row.label || operatorPrivateRoom;
						return (
							<li className="entry" key={row.name}>
								<div className="entry-head" data-one-line>
									<span className="entry-name">{name}</span>
									<span className="tag" data-tone="quiet">{row.visibility}</span>
									<div className="actions">
										{acts.asker(key, operatorRevokeAsk, askingAbout(operatorRevokeAsk, name))}
									</div>
								</div>
								{acts.confirm(key, {
									say: operatorLinkRemoveEffect,
									label: operatorLinkRemove,
									request: () => session.revokeRoomLink(row.name),
									about: name,
								})}
							</li>
						);
					})}
				</ul>
			</OperatorInventory>
			<OperatorInventory id="operatorNames" category="registrations" words={WORDS.registrations} {...inventory}>
				<ul className="entries">
					{state.registrations.map((row) => {
						const key = `nick:${row.sessionId}:${row.nick}`;
						return (
							<li className="entry" key={key}>
								<div className="entry-head" data-one-line>
									<span className="entry-name">{row.nick}</span>
									<span className="entry-meta">{row.sessionId.slice(0, 8)}</span>
									{
										/* The answer to "which session is that": when the holder
									    is the very connection this operator view reads the
									    directory through, say so. */
									}
									{row.you && <span className="tag" data-tone="quiet">{operatorYours}</span>}
									{
										/* No remove on your own name: the server refuses it, and
									    a control that can only refuse is not offered. */
									}
									{!row.you && (
										<div className="actions">
											{acts.asker(
												key,
												operatorRemoveAsk,
												askingAbout(operatorRemoveAsk, row.nick),
											)}
										</div>
									)}
								</div>
								{acts.confirm(key, {
									say: operatorNickRemoveEffect,
									label: operatorNickRemove,
									request: () => session.revokeNick(row.nick, row.sessionId),
									about: row.nick,
								})}
							</li>
						);
					})}
				</ul>
			</OperatorInventory>
			<OperatorInventory id="operatorSessions" category="sessions" words={WORDS.sessions} {...inventory}>
				<ul className="entries">
					{state.sessions.map((row) => {
						const key = `session:${row.id}`;
						const name = row.nick || operatorUnnamedPeer;
						return (
							<li className="entry" key={row.id}>
								<div className="entry-head" data-one-line>
									<span className="entry-name">{name}</span>
									<span className="tag" data-tone="quiet">{row.transport}</span>
									{
										/* The same eight characters, in the same clothes, as the
									    name rows above: it is what ties a registered nickname
									    to the connection holding it. */
									}
									<span className="entry-meta">{row.id.slice(0, 8)}</span>
									{row.you && <span className="tag" data-tone="quiet">{operatorYours}</span>}
									{
										/* No disconnect on your own connection: the server refuses
									    it, and a control that can only refuse is not offered. */
									}
									{!row.you && (
										<div className="actions">
											{acts.asker(
												key,
												operatorDisconnectAsk,
												askingAbout(operatorDisconnectAsk, operatorSessionNamed(name, row.id)),
											)}
										</div>
									)}
								</div>
								{acts.confirm(key, {
									say: operatorSessionDisconnectEffect,
									label: operatorSessionDisconnect,
									request: () => session.disconnectSession(row.id),
									about: operatorSessionNamed(name, row.id),
								})}
							</li>
						);
					})}
				</ul>
			</OperatorInventory>
			<OperatorInventory id="operatorRooms" category="rooms" words={WORDS.rooms} {...inventory}>
				<ul className="entries">
					{state.rooms.map((row) => {
						const key = `room:${row.id}`;
						const proof = ROOM_PROOF_FACE[row.proof];
						const { action, effect } = operatorRoomRemoveAct(row.kind);
						const name = row.name || operatorUnnamedPrivateRoom;
						return (
							<li className="entry" key={row.id} data-kind={row.kind}>
								<div className="entry-head" data-one-line>
									<span className="entry-name">{name}</span>
									<span className="tag" data-tone="quiet">
										{operatorRoomKind[row.kind] ?? row.kind}
									</span>
									{proof != null && <span className="tag" data-tone={proof.tone}>{proof.label}</span>}
									<div className="actions">
										{acts.asker(key, asking(action), askingAbout(asking(action), name))}
									</div>
								</div>
								{row.origin !== "" && <p className="entry-meta">{operatorRoomFrom(row.origin)}</p>}
								{row.retainedCapabilities !== null && (
									<p className="entry-meta">{operatorRoomRetains(row.retainedCapabilities)}</p>
								)}
								{row.members.length > 0 && (
									<p className="entry-meta">{operatorRoomWith(row.members)}</p>
								)}
								{acts.confirm(key, {
									say: effect,
									label: action,
									request: () => session.removeOperatorRoom(row.id),
									about: name,
								})}
							</li>
						);
					})}
				</ul>
			</OperatorInventory>
			<OperatorReferences
				scopeReady={scopeReady}
				inventory={state}
				// The pane's own acts mark the filter busy and keep its refusal. The
				// search in force stays, so a kind narrows what the words found.
				onFilter={(kind) =>
					acts.run(referencesFilterKey, () => session.searchOperator(state.selection, state.search, kind))}
				acts={acts}
			/>
			<OperatorInventory
				id="operatorRoomModeration"
				titleId="roomModerationTitle"
				wellId="roomModerationCapabilities"
				category="stewardships"
				words={WORDS.stewardships}
				{...inventory}
				after={
					<OperatorForgetRooms
						key={JSON.stringify([state.search, state.referenceKind])}
						inventory={state}
						scopeReady={scopeReady}
					/>
				}
			>
				<ul className="entries">
					{state.stewardships.map((row) => {
						const name = row.label || operatorPrivateRoom;
						return (
							<li className="entry" key={row.name} data-room={row.name}>
								<div className="entry-head" data-one-line>
									<span className="entry-name">{name}</span>
									<span className="tag" data-tone="quiet">{row.visibility}</span>
									{row.bridged && (
										<span className="tag" data-tone="quiet">{operatorBridgedPart}</span>
									)}
									{row.managerLink !== null && <span className="tag">{operatorManagerPart}</span>}
									{row.stewardLink !== null && <span className="tag">{operatorModeratorPart}</span>}
									{row.managerLink === null && row.stewardLink === null && (
										<span className="entry-meta">{operatorNoLinks}</span>
									)}
									<div className="actions">
										<Button
											variant="quiet"
											aria-label={askingAbout(operatorRoomLinksOpen, name)}
											onClick={(event) =>
												openModalFrom(event.currentTarget, () => setCard({ row, open: true }))}
										>
											{operatorRoomLinksOpen}
										</Button>
									</div>
								</div>
							</li>
						);
					})}
				</ul>
			</OperatorInventory>
			{card !== null && (
				<OperatorRoomLinksCard
					row={cardLive ?? card.row}
					open={card.open && cardLive !== null}
					onClose={() => setCard({ row: card.row, open: false })}
					acts={acts}
				/>
			)}
			<OperatorInventory id="operatorTrouble" category="trouble" words={WORDS.trouble} {...inventory}>
				<TroubleList rows={state.trouble} />
				<div className="actions">{acts.asker("trouble:all", operatorTroubleClearAsk)}</div>
				{acts.confirm("trouble:all", {
					say: operatorTroubleClearEffect,
					label: operatorTroubleClear,
					request: () => session.clearOperatorTrouble(),
				})}
			</OperatorInventory>
			<Section id="operatorReset" title={operatorResetTitle}>
				<p className="hint guidance">{operatorResetLead}</p>
				<ul className="entries ops-two-up">
					{OPERATOR_RESETS.map(({ scope, subject, act, label, effect, done }) => {
						const key = `reset:${scope}`;
						return (
							<li className="entry" key={scope}>
								<div className="entry-head">
									<span className="entry-name">{subject}</span>
									<div className="actions">{acts.asker(key, asking(act), asking(label))}</div>
								</div>
								{acts.confirm(key, {
									say: effect,
									label,
									request: () => session.resetOperatorScope(scope),
									done,
								})}
							</li>
						);
					})}
				</ul>
			</Section>
		</div>
	);
}
