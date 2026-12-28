// The live trace page.

export const tracePublishing = "Publishing";
export const traceOn = "On";
export const traceRefused = "Refused";
export const traceReconnecting = "Reconnecting…";

export const tracePublisherShared = "The shared session publishes every connection it opens";
export const tracePublisherTab = "This tab publishes every session it opens";
export function traceLead(publisher: string): string {
	return `${publisher}, direct messages included, to the live timeline: who it talked to and when, never the words. Room messages show their contents, which the room server publishes.`;
}
export const traceNowTitle = "This publisher";
export const traceEndpointLabel = "Endpoint";
