// The operator inventory's rows and pages, and the schemas that bound them.

import * as z from "zod/mini";
import {
	MAX_OPERATOR_CURSOR,
	MAX_OPERATOR_PAGE,
	MAX_TROUBLE_REASON_BYTES,
	MAX_TROUBLE_SOURCE_BYTES,
	OPERATOR_REFERENCE_KINDS,
	OPERATOR_ROOM_KINDS,
	OPERATOR_VISIBILITIES,
} from "../generated/application_data.ts";
import { boundedText, nonemptyText, nonnegativeSafeInteger, positiveSafeInteger } from "../schema.ts";
import type { OperatorCategory } from "./vocabulary.ts";

const MAX_OPERATOR_TEXT_CHARS = 64 * 1024;
const operatorText = boundedText(MAX_OPERATOR_TEXT_CHARS);
const operatorName = nonemptyText(MAX_OPERATOR_TEXT_CHARS);
const roomVisibility = z.enum(OPERATOR_VISIBILITIES);

export const StewardshipRowSchema = z.strictObject({
	name: operatorName,
	label: operatorText,
	visibility: roomVisibility,
	/** Which room this is, and as of when, as its directory wrote it. Forgetting
	 * the room hands it back, so another room by the same name stays. */
	version: operatorName,
	steward: z.nullable(operatorText),
	manager: z.nullable(operatorText),
	/** Whether an IRC bridge runs the room, so it takes a moderator link and no
	 * manager link, and only the bridge removes it. */
	bridged: z.boolean(),
	/** How many people are in the room now. */
	members: nonnegativeSafeInteger,
	/** How many milliseconds an empty private room had left before it is
	 * deleted, when the directory answered. */
	expiresIn: z.nullable(nonnegativeSafeInteger),
}).check(
	z.refine((row) => row.steward !== "" && row.manager !== ""),
);

export const OperatorLinkRowSchema = z.strictObject({
	name: operatorName,
	label: operatorText,
	visibility: roomVisibility,
	/** Which link this is. Revoking the ones an operator ticked hands it back,
	 * so a link made since stays. */
	version: operatorName,
});

export const OperatorRegistrationRowSchema = z.strictObject({
	nick: operatorText,
	sessionId: operatorText,
	/** Whether the holding session is the caller's own connection. */
	you: z.boolean(),
});
export const OperatorSessionRowSchema = z.strictObject({
	id: operatorText,
	transport: operatorText,
	nick: operatorText,
	/** Whether this row is the caller's own connection. */
	you: z.boolean(),
});

export const OperatorRoomRowSchema = z.strictObject({
	id: operatorText,
	kind: z.enum(OPERATOR_ROOM_KINDS),
	name: operatorText,
	origin: operatorText,
	proof: z.enum(["local", "authenticated", "session", "bridge"]),
	retainedCapabilities: z.nullable(nonnegativeSafeInteger),
	members: z.array(z.strictObject({ nick: operatorText, sessionId: operatorText, state: operatorText })).check(
		z.maxLength(MAX_OPERATOR_PAGE),
	),
	membersMore: z.boolean(),
});

export const OperatorReferenceRowSchema = z.strictObject({
	id: operatorName,
	kind: z.enum(OPERATOR_REFERENCE_KINDS),
	owner: operatorName,
	room: operatorText,
	member: operatorText,
	detail: operatorName,
	/** Whether it is the caller's own registration, which it cannot release. */
	you: z.boolean(),
});

export const OperatorTroubleRowSchema = z.strictObject({
	source: boundedText(MAX_TROUBLE_SOURCE_BYTES),
	reason: boundedText(MAX_TROUBLE_REASON_BYTES),
	count: positiveSafeInteger,
});

export type StewardshipRow = z.infer<typeof StewardshipRowSchema>;
export type OperatorLinkRow = z.infer<typeof OperatorLinkRowSchema>;
export type OperatorRegistrationRow = z.infer<typeof OperatorRegistrationRowSchema>;
export type OperatorSessionRow = z.infer<typeof OperatorSessionRowSchema>;
export type OperatorRoomRow = z.infer<typeof OperatorRoomRowSchema>;
export type OperatorReferenceRow = z.infer<typeof OperatorReferenceRowSchema>;
export type OperatorRoomKind = OperatorRoomRow["kind"];
export type OperatorTroubleRow = z.infer<typeof OperatorTroubleRowSchema>;

/** The rows each category's page carries. */
export interface OperatorRowsByCategory {
	stewardships: StewardshipRow[];
	links: OperatorLinkRow[];
	registrations: OperatorRegistrationRow[];
	sessions: OperatorSessionRow[];
	rooms: OperatorRoomRow[];
	references: OperatorReferenceRow[];
	trouble: OperatorTroubleRow[];
}

interface OperatorPageBase {
	revision: bigint;
	/** Where the next page starts, handed back unread, or null at the end. */
	next: string | null;
	/** Every row of this category matching the search, whether or not it was
	 * sent. A page is a page, and this is what the directory holds. */
	total: number;
}

/** One category's page. */
export type OperatorPageOf<C extends OperatorCategory> = OperatorPageBase & {
	category: C;
	rows: OperatorRowsByCategory[C];
};

export type OperatorPage = { [C in OperatorCategory]: OperatorPageOf<C> }[OperatorCategory];

/** A cursor as a directory writes it. */
export const operatorCursor = z.string().check(z.minLength(1), z.maxLength(MAX_OPERATOR_CURSOR));
