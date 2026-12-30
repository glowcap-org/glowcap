// The IRC gateway page. Its nouns come from the server's form description, so
// these sentences take them as arguments.

import { couldnt } from "./controls.ts";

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

export const gatewayRemoveRefused = (channel: string, connection: string, why: string): string =>
	couldnt(`remove ${channel} from ${connection}`, why);
export const gatewayCloseRefused = (connection: string, why: string): string => couldnt(`close ${connection}`, why);
