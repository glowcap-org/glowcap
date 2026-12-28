// The words of the operations panes and of the links a session has saved. The
// capabilities and panes themselves are named in `ops_catalog.ts`.

import { operatorLinksTitle, operatorNamesLead, operatorNamesTitle, operatorSessionsTitle } from "./operator.ts";
import { type OperatorReferenceKind, operatorSearchHasWords } from "../operator_vocabulary.ts";

/** Holdings, where the toggles live. The lead separates holding something now
 * from having saved it for next time. */
export const holdingsSharedLead = "Links this shared session has saved so it can use them again.";
export const holdingsLocalLead = "Links this session has saved so it can use them again.";
export const holdingsEditAsText = "Edit links as text";
export const holdingsEditAsControls = "Edit links as controls";

export const opsSearchLabel = "Search everything this directory holds";
export const opsSearchPlaceholder = "Search this directory";
export const opsSearchClear = "Clear";
export const opsListenerServingThisPage = "This listener serves this page, so it stays up.";
export const opsSweepKeep = "Keep them";
export const opsIrcBridgesWhat = "IRC bridges";
export const opsPeeringRoomLabel = "Room to publish";
export const opsPeeringAsLabel = "Listed here as";
export const peeringAsPlaceholder = "what this directory lists it as";
export const peeringPublishing = "publishing…";
export const peeringPublish = "Publish";
export const peeringPublishingAction = "Publishing…";
export const opsRefresh = "Refresh";
export const opsRefreshing = "Refreshing";
export function opsUnread(what: string): string {
	return `Rooms couldn’t load ${what}.`;
}
export const opsWorkBudgetsKept = "These work budgets are from the last time Rooms could read them.";
export const tracePublishing = "Publishing";
export const traceOn = "On";
export const traceRefused = "Refused";
export const traceReconnecting = "Reconnecting…";
export const opsListenersLoading = "listeners";
export const opsPeeredRoomsLoading = "peered rooms";
export const opsVisualizerStatusLoading = "visualizer status";
export const opsOperatorStateLoading = "the operator page";
export const opsDirectoryHoldingsLoading = "what this server holds";
export const opsOperatorPane = "operator page";
export const opsInspectPane = "inspect page";
/** A pane by the name its tab wears, for the card that says it broke. */
export const opsPanePart = (name: string): string => `${name} page`;

/** The Inspect page: each list it reads, what it is, and what an empty one
 * says. Inspect sees that a thing exists, never the thing. */
export interface OpsInspectSection {
	readonly title: string;
	readonly lead: string;
	readonly empty: string;
}
export const inspectLinks: OpsInspectSection = {
	title: operatorLinksTitle,
	lead: "Durable room entry links this directory publishes. Inspect sees that a link stands, never the link.",
	empty: "This directory publishes no durable room entry link.",
};
export const inspectRegistrations: OpsInspectSection = {
	title: operatorNamesTitle,
	lead: operatorNamesLead,
	empty: "No nickname is registered here.",
};
export const inspectSessions: OpsInspectSection = {
	title: operatorSessionsTitle,
	lead: "The peer sessions this directory is holding open, by what carries each one.",
	empty: "No other peer sessions are active.",
};
export const inspectRooms: OpsInspectSection = {
	title: "Rooms",
	lead: "Every room this directory holds, listed or private.",
	empty: "This directory holds no rooms.",
};
export const inspectOccupants: OpsInspectSection = {
	title: "Who is in a room",
	lead: "Each membership a room holds.",
	empty: "Nobody is in a room right now.",
};
export const inspectModerators: OpsInspectSection = {
	title: "Room moderators",
	lead: "Whether a moderator link has been issued, never the link itself.",
	empty: "This server owns no rooms right now.",
};
export const inspectBootstrap: OpsInspectSection = {
	title: "Published bootstrap",
	lead: "What this directory answers to on the wire.",
	empty: "This directory publishes no bootstrap.",
};
export const inspectTrouble: OpsInspectSection = {
	title: "Directory trouble",
	lead: "Recent failures the server recorded while it ran.",
	empty: "No trouble reported.",
};
export const inspectAdmission: OpsInspectSection = {
	title: "Work budgets",
	lead:
		"The rates and caps this directory admits work under, where each setting came from, and how much it admitted, refused, or coalesced.",
	empty: "This directory reports no work budgets.",
};
export const inspectLead =
	"What this directory holds, as the inspect capability sees it. Nothing on this page can be changed.";

/** Retained references, on the operator page. */
export const referenceKindLabels: Readonly<Record<OperatorReferenceKind, string>> = {
	membership: "Room memberships",
	line: "Direct messages",
	upload: "Uploads in flight",
	"foreign-room": "Peered rooms",
	"pending-peering": "Peerings being set up",
	registration: "Nickname claims",
	"offered-inbox": "Offered inboxes",
	signaling: "Signaling routes",
	"signal-exchange": "Signaling exchanges",
};
export const referencesTitle = "Retained references";
export const referencesLead =
	"Live connections this server is holding. Releasing one frees this server’s copy and leaves anyone else’s alone.";
export const referencesEmpty = "This server holds no independently releasable references.";
export function referencesSearchFor(label: string): string {
	return `Search this directory for ${label}`;
}
export const referenceReleaseEffect = "Frees this server’s copy only.";
export const referenceRelease = "Release this server’s copy";
export const referenceReleaseAsk = "Release…";
export const referencesSweepSubject: Counted = { one: "reference", many: "references" };
export const referencesSweepEffect = "Only this server’s copies are released. Whoever else holds one can still use it.";

/** The operator search box, and what the lists below it count. */
export const operatorSearching = "Searching this directory…";
export function operatorFilteredTo(kind: OperatorReferenceKind, search: string): string {
	const only = `Retained references show only “${referenceKindLabels[kind]}”.`;
	return operatorSearchHasWords(search) ? `${operatorCountsMatching(search)} ${only}` : only;
}
export const operatorCountsAll = "Every list below counts what this directory holds.";
export function operatorCountsMatching(search: string): string {
	return `Every list below counts what matches “${search}”.`;
}

/** What a sweep counts, as one of them and as several. */
export interface Counted {
	readonly one: string;
	readonly many: string;
}
function counted(count: number, { one, many }: Counted): string {
	return `${count} ${count === 1 ? one : many}`;
}

/** A sweep over a list, and how far it got. */
export const sweepStop = "Stop";
export const sweepStopping = "Stopping…";
/** A running sweep: how many rows are gone and how many still match. */
export function sweepProgress(past: string, done: number, left: number | null): string {
	return left === null ? `${past} ${done}` : `${past} ${done}, ${left} left`;
}
export function sweepAction(act: string, subject: Counted): string {
	return `${act} matching ${subject.many}`;
}

/** `count` is how many match as the question is asked. */
export function sweepConfirmation(
	search: string,
	referenceKind: OperatorReferenceKind | null,
	count: number,
	subject: Counted,
	effect: string,
): string {
	const scope = [
		operatorSearchHasWords(search) ? `the search “${search}”` : null,
		referenceKind === null ? null : `the kind “${referenceKindLabels[referenceKind]}”`,
	].filter((part) => part !== null).join(" and ");
	return `This applies to the ${
		counted(count, subject)
	} matching ${scope}. ${effect} Protected rows stay. Later batches can include newly matching rows.`;
}
export function sweepStopped(past: string, retired: number, subject: Counted): string {
	return `Stopped. ${sweepDone(past, retired, subject)}`;
}
/** For a reader who left the page while rows were still going. */
export function sweepLeft(past: string, retired: number, subject: Counted, left: number): string {
	return `Stopped when you left the page. ${sweepDone(past, retired, subject)} ${left} still match.`;
}
export function sweepDone(past: string, retired: number, subject: Counted): string {
	return `${past} ${counted(retired, subject)}.`;
}
export function sweepRefused(firstRefusal: string, past: string, retired: number, subject: Counted): string {
	return `${firstRefusal} ${sweepDone(past, retired, subject)}`;
}

export const operatorSweepNoProgress = "Matching rows remain, but the last batch retired none.";

/** The live trace page. */
export const tracePublisherShared = "The shared session publishes every connection it opens";
export const tracePublisherTab = "This tab publishes every session it opens";
export function traceLead(publisher: string): string {
	return `${publisher}, direct messages included, to the live timeline: who it talked to and when, never the words. Room messages show their contents, which the room server publishes.`;
}
export const traceNowTitle = "This publisher";
export const traceEndpointLabel = "Endpoint";

/** The listeners page. */
export const listenersLead = "Where this server accepts connections: one listener per transport, switched here.";
export const listenerServing = "This page";
export function listenerPortRefused(name: string): string {
	return `${name} is a whole number between 0 and 65535.`;
}
export function listenerKnobLabel(name: string, transport: string): string {
	return `${name} for the ${transport} listener`;
}
/** One name whichever way the switch stands, so its state is the only thing
 * that changes when it is pressed. */
export function listenerSwitchLabel(transport: string): string {
	return `${transport} listener`;
}
export function listenerCopyLocator(transport: string): string {
	return `Copy the ${transport} listener’s locator`;
}

/** The peering page. */
export function peeringListedAs(name: string): string {
	return `Listed here as ${name}.`;
}
export const peeringLead = "List a durable room from another directory here, and revoke what this tab published.";
export const peeringPublishTitle = "Publish a room";
export const peeringPickRoom = "Choose a room";
export function peeringSourceOption(room: string, directory: string): string {
	return `${room} on ${directory}`;
}
export const peeringNothingToPublish =
	"Nothing to publish yet. Hold a room link on another connected directory, and it will be offered here.";
export const peeringAsHint =
	"Anyone on this directory can enter it under that name. The room itself stays where it lives. The listing lasts until you revoke it or this directory connection ends.";
export const peeringRevokeAsk = "Revoke…";
export const peeringRevoke = "Revoke";
export const peeringRevokeLabel = (name: string) => `Revoke ${name}`;
export const peeringRevokeSay =
	"This directory stops listing the room. People who already reached it through here keep their access.";
export const peeringRevokeKeep = "Keep listed";
export const peeringPublishedTitle = "Published by this tab";
export const peeringPublishedEmpty = "No rooms are published from this tab.";

/** The operations index and its permission note. */
export const opsEditCapabilitySet = "Edit operations links";
export const opsNeedsAdmin = "Only a link that can administer this session can change these.";
export const opsNotFoundTitle = "Nothing answers this address";
export function opsNotFoundSaid(segment: string): string {
	return `/ops/${segment} isn’t one of the operations pages.`;
}
export const opsPagesSaid = "Each of these pages opens when this tab holds a link that fills it.";
export const opsPagesLabel = "Operations pages";
export const opsIndex = "The operations index";
export const opsNothingHeld =
	"Nothing is held yet. Each page below opens when this tab takes its link from the server that issued it.";
export const opsBrowserTroubleTitle = "Browser trouble";

/** The IRC gateway page. Its nouns come from the server's form description,
 * so these sentences take them as arguments. */
export const gatewayPrimaryOnly = "Only the main action on this form is supported.";
export function gatewayNoneYet(connectionsNoun: string): string {
	return `No ${connectionsNoun} yet.`;
}
export function gatewayOpenOneBelow(leaseNoun: string): string {
	return `Open one below. A ${leaseNoun} isn’t required.`;
}
export function gatewayNoLeases(leasesNoun: string, connectionNoun: string): string {
	return `No ${leasesNoun}. This ${connectionNoun} is kept, but not connected.`;
}
export function gatewayRemoveLeaseSay(label: string, lease: string, connection: string, say: string): string {
	return `${label} ${lease} from ${connection}? ${say}`;
}
export const gatewayOpenRoom = "Open room";
export function gatewayAddLease(leaseNoun: string): string {
	return `Add ${leaseNoun}`;
}
export function gatewayCloseLabel(connection: string): string {
	return `Close ${connection}`;
}
/** The button that asks before closing, so its label ends in an ellipsis. */
export function gatewayCloseAsk(connectionNoun: string): string {
	return `Close ${connectionNoun}…`;
}
/** Which server flag grants an operations capability. */
export function opsMintedWithFlag(flag: string): string {
	return `The server prints this link when started with ${flag}.`;
}
export function gatewayDeleteSavedSay(connection: string, connectionNoun: string): string {
	return `Close ${connection} and delete this saved ${connectionNoun}?`;
}
export function gatewayDeleteWithLeasesSay(
	connection: string,
	connectionNoun: string,
	count: number,
	leasesNoun: string,
): string {
	return `Close ${connection} and its ${count} bridged ${leasesNoun}, and delete this saved ${connectionNoun}?`;
}
/** Said under the form that opened a connection, which is now a card above it. */
export function gatewayOpened(connectionNoun: string, leaseNoun: string): string {
	return `The ${connectionNoun} is saved. Add a ${leaseNoun} to it above to connect.`;
}
export function gatewayKeep(connectionNoun: string): string {
	return `Keep ${connectionNoun}`;
}
export function gatewayClose(connectionNoun: string): string {
	return `Close ${connectionNoun}`;
}
export function listenerAbout(name: string): string {
	return `About ${name}`;
}
export function peeringFrom(source: string): string {
	return `from ${source}`;
}
