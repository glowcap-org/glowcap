// Action feedback and grouped presence narration share the product voice here.
import { ADMISSION_OWNER_LABELS, ADMISSION_SCOPE_LABELS, type RetryAdvice } from "../error_codes.ts";

export function retryLimit(advice: RetryAdvice): string {
	const scope = ADMISSION_SCOPE_LABELS[advice.scope];
	const owner = advice.owner == null ? "" : ` ${ADMISSION_OWNER_LABELS[advice.owner]}`;
	return `${scope}${owner}.`;
}
export const retryJoin = "Retry join";
/** A room that did not open, once nothing on screen says so. */
export function roomRefused(room: string, why: string): string {
	return `Rooms couldn’t open ${room}. ${why}`;
}
/** A room that was made, and did not open. */
export const roomMade = "The room was made. Open it from the sidebar.";
/** A room whose making was never confirmed. */
export const roomMayExist =
	"The room may already have been made. Look for it in the sidebar before you ask for it again.";
/** A refused join by a link nobody named. */
export const refusedRoomLink = "Room link";
export function dismissJoinRefusal(room: string): string {
	return `Dismiss the refused join to ${room}`;
}
export const retryCountdown = (seconds: number) => `Try again in ${seconds}s.`;

/** What the room saw under each nickname in a moment. A name that is
 * online again may now belong to another member. */
export type PresenceOutcome = "joined" | "online" | "offline" | "left" | "passed";
const PRESENCE_OUTCOMES: Readonly<Record<PresenceOutcome, string>> = {
	joined: "joined",
	online: "came online",
	offline: "went offline",
	left: "left",
	passed: "came and went",
};

export interface PresenceDescription {
	readonly text: string;
	readonly details?: string;
}

const PRESENT_NAMES = 5;

/** The log can abbreviate a crowd while keeping its names in the notice. */
export function describePresence(
	members: readonly (readonly [string, PresenceOutcome])[],
	keepDetails = false,
): PresenceDescription {
	const sentences: string[] = [];
	const full: string[] = [];
	let shortened = false;
	let available = PRESENT_NAMES;
	let largest: { at: number; size: number; verb: string } | undefined;
	for (const [outcome, verb] of Object.entries(PRESENCE_OUTCOMES)) {
		const names = members.filter(([, held]) => held === outcome).map(([name]) => proseName(name));
		if (names.length === 0) continue;
		if (largest == null || names.length > largest.size) {
			largest = { at: sentences.length, size: names.length, verb };
		}
		const sentence = `${nameRun(names)} ${verb}.`;
		full.push(sentence);
		const visible = Math.min(available, names.length > 3 ? 2 : names.length);
		available -= visible;
		shortened ||= visible < names.length;
		sentences.push(visible === names.length ? sentence : `${shortNameRun(names, visible)} ${verb}.`);
	}
	// Keep an open or focused disclosure in place while a group changes.
	if (keepDetails && !shortened && largest != null) {
		const { at, size, verb } = largest;
		sentences[at] = `${memberCount(size)} ${verb}.`;
		shortened = true;
	}
	return { text: sentences.join(" "), details: shortened ? full.join(" ") : undefined };
}

function nameRun(names: readonly string[]): string {
	if (names.length > 2) return `${names.slice(0, -1).join(", ")}, and ${names[names.length - 1]}`;
	return names.join(" and ");
}

function shortNameRun(names: readonly string[], visible: number): string {
	if (visible === 0) return memberCount(names.length);
	const remaining = names.length - visible;
	return nameRun([...names.slice(0, visible), remaining === 1 ? "1 other" : `${remaining} others`]);
}

function memberCount(size: number): string {
	return size === 1 ? "1 member" : `${size} members`;
}

function proseName(name: string): string {
	const quoted = /[\s,]/u.test(name) || name.includes('"') || name.includes("\\");
	return quoted ? JSON.stringify(name) : name;
}
