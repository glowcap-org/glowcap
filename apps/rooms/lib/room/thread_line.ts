// Where a line belongs, where a direct prompt was sent, and what act it performs.
// A line with no place is in the main stream. A thread is named by a word of 32
// lowercase hex characters, which whoever opens the thread mints.

import { MAX_LINE_ACT_BODY_BYTES } from "../application_data.ts";
import { subjectLinkShaped } from "./subject.ts";

export const DIRECT_SESSION_PLACE = "direct-session";

/** `unreadable` is a place or act the room stated that this build cannot read.
 * Such a line is never the main stream's, so it carries no word. */
export type LinePlace =
	| { readonly kind: "opens" | "in"; readonly word: string }
	| { readonly kind: typeof DIRECT_SESSION_PLACE }
	| { readonly kind: "unreadable" };

export const ACT_VERBS = ["stop", "answer", "set"] as const;

/** A request to a live object: its share link, a verb, and the verb's
 * argument bytes in lowercase hex. */
export interface LineAct {
	readonly on: string;
	readonly verb: (typeof ACT_VERBS)[number];
	readonly body: string;
}

/** What a thread word is: 32 lowercase hex characters. */
export const WORD = /^[0-9a-f]{32}$/;

/** A room thread place or the marker for a DM sent from an agent session.
 * No place, which is `null`, `undefined`, or empty, reads as
 * `undefined`. A place that is stated but unreadable is `unreadable`, so the
 * line stays out of the main chat instead of passing for one of its lines. */
export function readPlace(value: unknown): LinePlace | undefined {
	if (value == null || value === "") return undefined;
	if (value === DIRECT_SESSION_PLACE) return { kind: DIRECT_SESSION_PLACE };
	if (typeof value !== "string") return { kind: "unreadable" };
	const colon = value.indexOf(":");
	const kind = value.slice(0, colon);
	const word = value.slice(colon + 1);
	if (colon < 0 || (kind !== "opens" && kind !== "in") || word.length !== 32 || !WORD.test(word)) {
		return { kind: "unreadable" };
	}
	return { kind, word };
}

export function encodePlace(place: LinePlace): string {
	switch (place.kind) {
		case "unreadable":
			return "";
		case DIRECT_SESSION_PLACE:
			return DIRECT_SESSION_PLACE;
		default:
			return `${place.kind}:${place.word}`;
	}
}

/** The act a room stated as `[on, verb, body]`, or `undefined` when the line
 * performs none or the value is not one. */
export function readAct(value: unknown): LineAct | undefined {
	if (!Array.isArray(value) || value.length !== 3) return undefined;
	const [on, verb, body] = value;
	if (
		typeof on !== "string" || !subjectLinkShaped(on) || typeof body !== "string" ||
		body.length > 2 * MAX_LINE_ACT_BODY_BYTES ||
		body.length % 2 !== 0 || /[^0-9a-f]/.test(body)
	) return undefined;
	for (const known of ACT_VERBS) {
		if (verb === known) return { on, verb: known, body };
	}
	return undefined;
}

/** Whether the main stream leaves the line out: a thread's own lines, and a
 * line whose place cannot be read. The thread's opener, which anchors it
 * there, stays. Such a line is neither counted as unread nor announced. */
export function outOfMain(place: LinePlace | undefined): boolean {
	return place?.kind === "in" || place?.kind === "unreadable";
}

/** The place and act a line states, each left out when the line states none,
 * so a spread adds no key for a main-stream line. */
export function placed(place: unknown, act: unknown): { place?: LinePlace; act?: LineAct } {
	const does = readAct(act);
	// An act that is stated but unreadable belongs to a thread this build
	// cannot place, so its line cannot be the main stream's.
	const where = readPlace(place) ??
		(act != null && act !== "" && does == null ? { kind: "unreadable" as const } : undefined);
	return { ...(where == null ? {} : { place: where }), ...(does == null ? {} : { act: does }) };
}

/** A row of a room's history as the seat answers it: the place as text and
 * the act as the text of its JSON list, each empty when the line has none. */
export function readRowParts(place: unknown, act: unknown): { place?: LinePlace; act?: LineAct } {
	let parsed = act;
	if (typeof act === "string" && act !== "") {
		try {
			parsed = JSON.parse(act);
		} catch {
			// Keep the stated value so a malformed act cannot become a main-stream line.
		}
	}
	return placed(place, parsed);
}

/** `text` as an act's body is written: its UTF-8 bytes in lowercase hex. */
export function actBody(text: string): string {
	return [...new TextEncoder().encode(text)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

/** The text an act's body holds, or null when its bytes are not UTF-8. */
export function actText(body: string): string | null {
	const bytes = new Uint8Array(body.length / 2);
	for (let at = 0; at < bytes.length; at++) bytes[at] = parseInt(body.slice(at * 2, at * 2 + 2), 16);
	try {
		return new TextDecoder("utf-8", { fatal: true }).decode(bytes);
	} catch {
		return null;
	}
}

/** An act as a line's command states it: the JSON list `[on, verb, body]`. */
export function encodeAct(act: LineAct): string {
	return JSON.stringify([act.on, act.verb, act.body]);
}

/** The setting a `set` act's body names and the value it gives it, or null
 * when the body is not `{"id", "value"}`. */
export function readSet(body: string): { id: string; value: string | boolean } | null {
	try {
		const set: unknown = JSON.parse(actText(body) ?? "");
		if (typeof set !== "object" || set == null || !("id" in set) || !("value" in set)) return null;
		const { id, value } = set;
		return typeof id === "string" && (typeof value === "string" || typeof value === "boolean")
			? { id, value }
			: null;
	} catch {
		return null;
	}
}

/** Whether a set act requests setup of a dormant direct-message session. */
export function readPrepare(body: string): boolean {
	try {
		const value: unknown = JSON.parse(actText(body) ?? "");
		return typeof value === "object" && value !== null && Object.keys(value).length === 1 &&
			"prepare" in value && value.prepare === true;
	} catch {
		return false;
	}
}
