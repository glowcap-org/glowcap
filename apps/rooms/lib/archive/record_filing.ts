// How a recorded line files: where it belongs, what it does, and the number its
// author keeps it under. A row writes these as one JSON object after its links,
// and only for a line that has some. The Rust application owns what a place, an
// act, and a number may say; this checks the shape and the bounds, so a replay
// files each line where the room put it.

import { utf8Fits } from "../limits.ts";
import { type LineAct, type LinePlace, readAct, readPlace } from "../room/thread_line.ts";

/** What a line files under. Each part is left out when the line has none. */
export interface LineFiling {
	readonly place?: LinePlace;
	readonly act?: LineAct;
	/** A direct line's number in its author's workspace. */
	readonly number?: number;
}

const UNREAD = "an archive line filing does not read";
const KEYS = ["place", "act", "number"] as const;

/** `filing` without the parts it leaves out. */
function present(filing: LineFiling): LineFiling {
	return Object.fromEntries(Object.entries(filing).filter(([, value]) => value != null));
}

/** The parts of `record` a page keeps on the line it shows. */
export function filingOf(record: LineFiling): LineFiling {
	return present({ place: record.place, act: record.act, number: record.number });
}

/** The record's filing as a document's keys: the place as text, the act as its
 * three values, and the number. */
export function filingDocument(filing: LineFiling): {
	place?: string;
	act?: readonly [string, string, string];
	number?: number;
} {
	const { place, act, number } = filing;
	return Object.fromEntries(
		Object.entries({
			place: place == null ? undefined : place.kind === "unreadable" ? "" : `${place.kind}:${place.word}`,
			act: act == null ? undefined : [act.on, act.verb, act.body],
			number,
		}).filter(([, value]) => value != null),
	);
}

/** The record's filing as the row's value, or `undefined` when it has none. */
export function filingText(filing: LineFiling): string | undefined {
	const wire = filingDocument(filing);
	return Object.keys(wire).length === 0 ? undefined : JSON.stringify(wire);
}

/** Read the parts a document names: a place that is not one, an act that does
 * not read, a number that is not a positive safe integer, and an empty filing
 * are all refused, because a record writes none of them. */
export function parseFiling(raw: { place?: unknown; act?: unknown; number?: unknown }): LineFiling {
	const place = readPlace(raw.place);
	if (raw.place !== undefined && (place == null || place.kind === "unreadable")) {
		throw new Error(UNREAD);
	}
	const act = readAct(raw.act);
	if (raw.act !== undefined && act == null) throw new Error(UNREAD);
	const { number } = raw;
	if (number !== undefined && (typeof number !== "number" || !Number.isSafeInteger(number) || number < 1)) {
		throw new Error(UNREAD);
	}
	const filing = present({ place, act, number });
	if (Object.keys(filing).length === 0) throw new Error(UNREAD);
	return filing;
}

/** A row's last value: JSON text holding an object of only the keys the line
 * files under. */
export function parseFilingText(raw: unknown, maxBytes: number): LineFiling {
	let parsed: unknown = null;
	try {
		if (typeof raw === "string" && utf8Fits(raw, maxBytes)) parsed = JSON.parse(raw);
	} catch {
		// tolerant: text that does not parse is refused as not a document below.
	}
	if (parsed === null || typeof parsed !== "object" || Array.isArray(parsed)) {
		throw new Error(UNREAD);
	}
	const document: Record<string, unknown> = Object.fromEntries(Object.entries(parsed));
	if (Object.keys(document).some((key) => !KEYS.some((known) => known === key))) {
		throw new Error(UNREAD);
	}
	return parseFiling(document);
}
