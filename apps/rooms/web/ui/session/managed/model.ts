// Coordinates describe separately held fields. They are never bearer links.
import type { MemberProfile } from "../../../../lib/room/presence.ts";
import * as z from "zod/mini";
import { MAX_LINE_LINKS, MAX_SUBJECT_LINK, MAX_WORD_BYTES } from "../../../../lib/application_data.ts";
import { ARCHIVE_SHARE_KINDS } from "../../../../lib/archive/handover.ts";
import type { RoomsPermission } from "../../../../lib/session_content_data.ts";
import type { DirectoryMember, RoomEvent, RoomInfo } from "../../../../lib/directory_publications.ts";
import type { Presence } from "../../../../lib/room/presence.ts";
import type { RoomFacts } from "../../../../lib/room/message.ts";
import type { RoomPolicy } from "../../../../lib/room/policy.ts";

export type FieldKey = string;
export interface Coordinate {
	role: string;
	key: FieldKey;
}
/** Whether a parsed receipt value is a coordinate: a named role and held key. */
export function isCoordinate(raw: unknown): raw is Coordinate {
	return raw != null && typeof raw === "object" &&
		"role" in raw && typeof raw.role === "string" && "key" in raw && typeof raw.key === "string";
}
export function coordinate(role: string, key: FieldKey): string {
	return JSON.stringify({ role, key });
}
export function fieldKey(): FieldKey {
	const bytes = crypto.getRandomValues(new Uint8Array(16));
	if (bytes.subarray(0, 8).every((byte) => byte === 0) || bytes.subarray(8).every((byte) => byte === 0)) {
		return fieldKey();
	}
	return [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}
export interface DirectoryIntent {
	id: string;
	access: FieldKey;
	source?: FieldKey;
	name?: FieldKey;
	inbox?: FieldKey;
	home: boolean;
	nick: string;
	assignedNick?: string;
	nickAllocation: "exact" | "automatic";
	standing: string | null;
}
interface PostedLine {
	id: number;
	handle: FieldKey;
}
export interface RoomIntent {
	audience?: string[];
	kind: "room";
	id: string;
	directory: string;
	name: string;
	source?: FieldKey;
	inbox?: FieldKey;
	access: FieldKey | null;
	accepted?: FieldKey;
	publicEntry?: { access: FieldKey };
	/** Exact public generation. Descriptive even after acquiring a linked entrance. */
	publication?: string;
	seat?: FieldKey;
	subject?: FieldKey;
	files?: FieldKey;
	moderator?: FieldKey;
	control: FieldKey | null;
	lines?: PostedLine[];
	reconnect: "manual" | "requested";
	profile?: MemberProfile;
	standing: string | null;
	draft: string;
	/** The draft kept for each thread that has one. */
	threadDrafts?: { word: string; draft: string }[];
}
/** Point `row` at room access `access` and ask to join through it. What the
 * earlier access was accepted or published as no longer describes the row. */
export function takeRoomAccess(row: RoomIntent, access: FieldKey): void {
	row.access = access;
	row.reconnect = "requested";
	delete row.accepted;
	delete row.publicEntry;
	delete row.publication;
}
/** Point `row` at the listing `publication` of its directory, entered with
 * directory access `access`, and ask to join by name. What the earlier
 * access was accepted as no longer describes the row. */
export function takePublicEntry(row: RoomIntent, access: FieldKey, publication: string): void {
	row.access = null;
	row.publicEntry = { access };
	row.publication = publication;
	row.reconnect = "requested";
	delete row.accepted;
}
export interface DirectIntent {
	kind: "direct";
	id: string;
	directory: string;
	peer: string;
	source?: FieldKey;
	inbox?: FieldKey;
	access: FieldKey | null;
	introduction?: { access: FieldKey; name: FieldKey; callback: FieldKey; registration: string; opening: string };
	/** The openings of the introductions this row took, which a reopening keeps. */
	openings?: string[];
	lines?: PostedLine[];
	closed: boolean;
	draft: string;
}
export type ConversationIntent = RoomIntent | DirectIntent;
/** The exact live authority and naming selected for a conversation, independent of drafts. */
export function conversationIdentity(row: ConversationIntent, access = row.access): string {
	return JSON.stringify([
		row.kind,
		row.id,
		row.directory,
		row.source,
		row.kind === "room" && row.seat != null ? null : access,
		row.kind === "room"
			? [row.name, row.seat != null ? row.seat : [row.accepted, row.publicEntry]]
			: [row.peer, row.introduction],
	]);
}
export interface ReceivedArchive {
	id: string;
	channel: string;
	directory: string;
	kind: "room" | "direct" | "standing";
	conversation: string | null;
	from: string;
	access: FieldKey;
	source: FieldKey;
	durable: boolean;
}
export interface WorkspaceIntent {
	version: 1;
	archiveShares?: ReceivedArchive[];
	/** The bots this person operates, each by its held operator link. */
	bots?: { id: string; link: FieldKey }[];
	accesses?: {
		id: string;
		access?: FieldKey | null;
		control?: FieldKey | null;
		issue?:
			| { unsaved: { sequence: number; revision: number } }
			| { saved: { slot: number; generation: number } };
	}[];
	directories: DirectoryIntent[];
	conversations: ConversationIntent[];
	invitations: {
		id: string;
		directory: string;
		label: string;
		from: string;
		authority: { role: "offer" | "roomAccess"; key: FieldKey };
		source?: FieldKey;
	}[];
	active: string | null;
	standing: string;
	ignored: string[];
	keepHistory: boolean;
	historyErasure?: string;
	connection: "fastest" | "webrtc" | "relay";
	archive: FieldKey | null;
	archiveControl: FieldKey | null;
	operators: FieldKey[];
	operations?: {
		kind: string;
		handle: Coordinate;
		connection?: { operation: string; gateway: Coordinate; id: string };
	}[];
	peering: { id: string; directory: string; name: string; room: FieldKey; lease: FieldKey }[];
}
export interface WorkspaceSnapshot {
	revision: string;
	intent: WorkspaceIntent;
	/** The address each `intent.directories` row was dialed through, in row
	 * order: `ocapn://<key>.iroh` or `host:port`, never a secret. Null for a
	 * row whose saved link the session cannot show. */
	addresses: (string | null)[];
}
export interface UseView {
	status: "active" | "paused" | "revoked" | "outOfScope";
	effective?: { permissions: RoomsPermission[] };
}
/** Whether `access` is active and carries `permission`. */
export function permitted(access: UseView, permission: RoomsPermission): boolean {
	return access.status === "active" && access.effective?.permissions.includes(permission) === true;
}
export interface ObservationView {
	cursor: Uint8Array;
	source: UseView;
	changed: boolean;
	resync: boolean;
}
export interface EffectView {
	operation: string;
	status: string;
	resumable: boolean;
	/** Its source let the receipt go. The session keeps it only to answer a
	 * second send of the same operation, so it is no open change. */
	released: boolean;
}
/** An archive coordinate as the wire carries it. Mirrors ArchiveCoordinates
 * in lib/archive/protocol.ts, which owns no JSON schema. */
export const HistoryCoordinateSchema = z.object({
	source: z.string(),
	generation: z.string(),
	id: z.string(),
});

/** One membership failure a supervision report holds. A leave has its own
 * id, apart from every row's, and names what it leaves (`of`), the
 * directory's locator, the room or person (`name`, empty for a directory),
 * and whether its row changed or went (`retired`), since the membership it
 * ends is no longer the row's. A leave the place refused for good is `final`:
 * the session no longer tries it, and only a dismissal clears it. */
const MembershipFailureSchema = z.object({
	target: z.object({
		kind: z.string(),
		id: z.string(),
		of: z.optional(z.enum(["room", "directory", "direct"])),
		directory: z.optional(z.string()),
		name: z.optional(z.string()),
		retired: z.optional(z.enum(["changed", "removed"])),
	}),
	reason: z.string(),
	failure: z.optional(z.unknown()),
	final: z.optional(z.boolean()),
});
/** The session's membership report, which every page reads: the failures that
 * stand, the latest act generation answered for each row and for each leave,
 * the acts still under way on each, and the failure of the supervision
 * itself. */
const MembershipReportSchema = z.object({
	failures: z.optional(z.array(MembershipFailureSchema)),
	answered: z.optional(z.record(z.string(), z.number())),
	retrying: z.optional(z.array(z.string())),
	leavesAnswered: z.optional(z.record(z.string(), z.number())),
	leavesRetrying: z.optional(z.array(z.string())),
	sourceFailure: z.optional(z.string()),
	failure: z.optional(z.unknown()),
});
export type MembershipReport = z.infer<typeof MembershipReportSchema>;
export type MembershipFailure = z.infer<typeof MembershipFailureSchema>;

/** The activity payloads the wire produces, discriminated by their `kind`
 * tag. The schema is the one definition of these shapes: the type, the kind
 * set, and the validator all derive from it. The schema proves the envelope
 * the runtime fabricates (kind tags, strings, booleans, enums, numbers,
 * coordinates) and stays optional so a partial notice degrades to no
 * effect rather than a wrong one. Embedded domain payloads (RoomInfo,
 * DirectoryMember, RoomEvent, RoomPolicy, Presence, RoomFacts) carry their
 * producer's proof: each owns a peer-wire schema in lib/ that validated it
 * at ingress, and re-litigating those content limits here could only drop a
 * rendered line. The Rust producer in session/managed/activity/projection.rs
 * owns these shapes. Its reader merges recorded history into the line
 * notice. */
const ActivityNoticeSchema = z.discriminatedUnion("kind", [
	z.object({ kind: z.literal("membership"), report: MembershipReportSchema }),
	z.object({ kind: z.literal("unavailable") }),
	z.object({
		kind: z.literal("discoverySnapshot"),
		snapshot: z.optional(z.object({
			rooms: z.array(z.custom<RoomInfo>(() => true)),
			peers: z.array(z.custom<DirectoryMember>(() => true)),
			omitted: z.number(),
		})),
	}),
	z.object({ kind: z.literal("discoveryChanged"), event: z.optional(z.custom<RoomEvent>(() => true)) }),
	z.object({
		kind: z.literal("registered"),
		nick: z.optional(z.string()),
		registration: z.optional(z.string()),
		/** The transport the directory's connection runs over, or null when the
		 * session had closed before the runtime could read it. */
		transport: z.optional(z.nullable(z.string())),
	}),
	z.object({
		kind: z.enum(["mintInboxFor", "directRequested"]),
		peer: z.optional(z.string()),
		registration: z.optional(z.string()),
		opening: z.optional(z.nullable(z.string())),
	}),
	z.object({ kind: z.literal("ready") }),
	z.object({ kind: z.literal("threadPublicationsChanged") }),
	z.object({ kind: z.literal("ended"), reason: z.optional(z.string()) }),
	z.object({ kind: z.literal("policy"), policy: z.optional(z.custom<RoomPolicy>(() => true)) }),
	z.object({
		kind: z.literal("occupancy"),
		listed: z.optional(z.boolean()),
		claimable: z.optional(z.nullable(z.boolean())),
	}),
	z.object({
		kind: z.literal("authority"),
		authority: z.optional(z.enum(["room", "steward", "manager"])),
		token: z.optional(z.string()),
		claimable: z.optional(z.boolean()),
	}),
	z.object({ kind: z.literal("typing"), name: z.optional(z.string()), on: z.optional(z.boolean()) }),
	z.object({ kind: z.enum(["handRoom", "offerRoom"]), label: z.optional(z.string()) }),
	z.object({
		kind: z.enum(["handArchive", "offerArchive"]),
		directory: z.optional(z.string()),
		scope: z.enum(ARCHIVE_SHARE_KINDS),
		conversation: z.optional(z.nullable(z.string())),
	}),
	z.object({
		kind: z.literal("line"),
		from: z.optional(z.string()),
		text: z.optional(z.string()),
		marker: z.optional(z.nullable(z.object({
			id: z.number(),
			change: z.enum(["said", "edited", "refiled", "withdrawn"]),
		}))),
		metadata: z.optional(z.nullable(z.object({
			presence: z.optional(z.custom<Presence>(() => true)),
			presenceMoment: z.optional(z.literal(true)),
			facts: z.optional(z.custom<RoomFacts>(() => true)),
			operation: z.optional(z.nullable(z.string())),
		}))),
		previewUrls: z.optional(z.array(z.string())),
		/** The kind and link of each live object the line links, as the session
		 * tells them. Words and links are ASCII, so a character bound is the
		 * byte bound. */
		links: z.optional(
			z.array(
				z.tuple([
					z.string().check(z.maxLength(MAX_WORD_BYTES)),
					z.string().check(z.maxLength(MAX_SUBJECT_LINK)),
				]),
			)
				.check(z.maxLength(MAX_LINE_LINKS)),
		),
		/** Where the room said the line, as `opens:<word>` or `in:<word>`. */
		place: z.optional(z.nullable(z.string())),
		/** The act the line performs in its thread, as `[link, verb, body]`. */
		act: z.optional(z.nullable(z.tuple([z.string(), z.string(), z.string()]))),
		/** A direct line's number in its author's workspace. */
		number: z.optional(z.nullable(z.int().check(z.positive()))),
		history: z.optional(z.nullable(HistoryCoordinateSchema)),
	}),
]);
export type ActivityNotice = z.infer<typeof ActivityNoticeSchema>;

/** Narrow an activity payload to a known, well-formed notice. A kind newer
 * than this build, or a malformed payload, is not acted on. Each consumer
 * then acts only on the kinds it owns. */
export function activityNotice(raw: unknown): ActivityNotice | null {
	const parsed = z.safeParse(ActivityNoticeSchema, raw);
	return parsed.success ? parsed.data : null;
}

export interface ActivityEvent<Notice = ActivityNotice | null> {
	/** When the session accepted this event, in Unix milliseconds. */
	at: number;
	target: { kind: "discovery" | "directory" | "room" | "direct" | "archive" | "session"; id: string };
	notice: Notice;
	files?: import("../../../../../../zig-out/wasm/rooms/rooms_browser.js").RoomsManagedFile[];
	authority?: import("../../../../../../zig-out/wasm/rooms/rooms_browser.js").RoomsManagedIncoming;
	route?: import("../../../../../../zig-out/wasm/rooms/rooms_browser.js").RoomsManagedIncoming;
}
export interface ActivityPage<Notice = ActivityNotice | null> {
	cursor: string;
	gap?: boolean;
	/** The event at this cursor is not this reader's to see. */
	unavailable?: boolean;
	event?: ActivityEvent<Notice>;
}
/** One read of the journal: a page, and the cursor the journal ended at when
 * it was read. */
export type ActivityRead<Notice = ActivityNotice | null> = ActivityPage<Notice> & { head: string };

/** The saved row that names the access this tab views. */
export const ACTIVE_VIEW = "active-view";
