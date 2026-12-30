// The listeners page.

import { couldnt } from "./controls.ts";

export const opsListenerServingThisPage = "This listener serves this page, so it stays up.";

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
export function listenerAbout(name: string): string {
	return `About ${name}`;
}

export const listenerUpRefused = (transport: string, why: string): string =>
	couldnt(`bring up the ${transport} listener`, why);
export const listenerDownRefused = (transport: string, why: string): string =>
	couldnt(`take down the ${transport} listener`, why);
