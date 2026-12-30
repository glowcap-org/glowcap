// The peering page.

import { couldnt } from "./controls.ts";

export const opsPeeringRoomLabel = "Room to publish";
export const opsPeeringAsLabel = "Listed here as";
export const peeringAsPlaceholder = "what this directory lists it as";
export const peeringPublishing = "publishing…";
export const peeringPublish = "Publish";
export const peeringPublishingAction = "Publishing…";

export function peeringListedAs(name: string): string {
	return `Listed here as ${name}.`;
}
export const peeringLead = "List a durable room from another directory here, and revoke what this session published.";
export const peeringPublishTitle = "Publish a room";
export const peeringPickRoom = "Choose a room";
export function peeringSourceOption(room: string, directory: string): string {
	return `${room} on ${directory}`;
}
export const peeringNothingToPublish =
	"Nothing to publish yet. Hold a room link on another connected directory, and it will be offered here.";
export const peeringAsHint =
	"Anyone on this directory can enter it under that name. The room itself stays where it lives. The listing lasts until you revoke it or this directory connection ends.";
export const peeringFailed = "This room isn’t listed here. Revoke it to use the name again.";
export const peeringRevokeAsk = "Revoke…";
export const peeringRevoke = "Revoke";
export const peeringRevokeLabel = (name: string) => `Revoke ${name}`;
export const peeringRevokeSay =
	"This directory stops listing the room. People who already reached it through here keep their access.";
export const peeringRevokeKeep = "Keep listed";
export const peeringPublishedTitle = "Published by this session";
export const peeringPublishedEmpty = "No rooms are published from this session.";
export function peeringFrom(source: string): string {
	return `from ${source}`;
}

export const publishRefused = (room: string, why: string): string => couldnt(`publish ${room}`, why);
