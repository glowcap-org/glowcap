// The member card: who this is, what they are called where, whether a direct
// message can reach them, and the reader's own introduction. It loads with the
// card's body.

import { couldnt } from "./controls.ts";

export const profileRefused = (room: string, why: string): string => couldnt(`save your profile in ${room}`, why);

export const memberYou = "You";
export const memberAMember = "A member";
export function memberOf(room: string): string {
	return `A member of ${room}`;
}
export const memberYourNames = "Your names";
export const memberNoNameYet = "No directory has granted you one yet";
export const memberGrantedBy = "Granted by";
export const memberNoDirectoryNamed = "No directory has granted this name";
export const memberPresence = "Presence";
export const memberNetwork = "Network";
export const memberNoDirectoryNamedYou = "No directory has named you yet";
export function memberCanMessage(name: string): string {
	return `You can message ${name} here`;
}
export const memberNotReachable = "Not reachable on this directory";
export function memberMessageDirectly(name: string): string {
	return `Message ${name} directly`;
}
export function memberManageBridgeIdentity(bridge: string): string {
	return `Manage your ${bridge} identity…`;
}
export const memberProfileText = {
	introduction: "Introduction",
	card: "Room introduction",
	type: "Member type",
	undeclared: "Unspecified",
	add: "Introduce yourself",
	edit: "Edit room profile",
	scope: "Visible to members of this room. Clear both fields to remove it.",
	singleLine: "Use a single line for your introduction.",
	save: "Save profile",
	saving: "Saving…",
	cancel: "Cancel",
	title: (room: string) => `Your profile in #${room}`,
} as const;
