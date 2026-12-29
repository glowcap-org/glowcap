// What the join card asks, and where each of its answers comes from.
//
// The card is the one surface in this application with several fields and
// several ways of being reached, so it is where the act model in `intent.ts`
// earns its keep. Everything here is a pure function of an act, what the
// reader has typed under it, and what this browser remembers. The whole
// question can therefore be answered in a test without a page.

import { LocalRefusal } from "../../lib/text/failure.ts";
import * as z from "zod/mini";
import { type DirId, dirId, dirMarkIn, type DirView, liveRoomNames } from "./directory.ts";
import type { JoinNickTarget } from "./join_nick.ts";
import type { RefusedJoin } from "./admission_feedback.ts";
import { refusedRoomLink } from "../../lib/text/admission.ts";
import { directoryName } from "./text.ts";
import { noDirectoryName } from "../../lib/text/directory.ts";
import { applicationModule, directoryId, inspectCapability, inspectDirectory } from "./application.ts";
import {
	openRoomPolicy,
	policyForRoomPreset,
	privateRoomPolicy,
	type RoomPolicy,
	type RoomPreset,
	standingOffered,
} from "./room_policy.ts";
import {
	joinLeadLink,
	joinLeadNamedDirectory,
	joinLeadNamedRoom,
	joinLeadPlain,
	joinLeadPressedRoom,
	joinPrivateRoomTaken,
} from "../../lib/text/join.ts";
import {
	type Act,
	type Answer,
	current,
	type Edits,
	type Firmness,
	type Given,
	keepable,
	type Remembered,
	settle,
	type Source,
} from "./intent.ts";

export const JOIN_DEFAULT_ROOM = "general";
export const JOIN_DEFAULT_NICK = "guest";
/** Shape of an address, used when this page's own address is not known yet. */
export const JOIN_ADDRESS_SHAPE = "ocapn://designator.transport";

interface DirectoryDestination {
	readonly id: DirId;
	readonly address: string;
}
export interface DirectoryDestinationContext {
	readonly home: DirId | null;
	/** What an empty address means: the home directory, else the directory of
	 * the server that served this page. */
	readonly defaultDirectory: DirectoryDestination | null;
	/** The directory of the server that served this page. */
	readonly served?: DirectoryDestination | null;
	/** Whether this page has lost that server, or never reached it. */
	readonly serverAway?: boolean;
}

export function directoryDestinationContext(
	home: DirectoryDestination | null,
	servedAddress: string | null,
	resolve: (address: string) => DirId | null,
	serverAway = false,
): DirectoryDestinationContext {
	const servedId = servedAddress == null ? null : resolve(servedAddress);
	const served = servedId == null || servedAddress == null ? null : { id: servedId, address: servedAddress };
	return { home: home?.id ?? null, defaultDirectory: home ?? served, served, serverAway };
}

/** Whether typed text is a room link: a sturdyref, told apart by the swissnum
 * path it carries. The same tell `/join` uses, so the command and the join
 * card cannot disagree about what a paste is. */
export function looksLikeRoomLink(value: string): boolean {
	return askedJoin(value)?.kind === "link";
}

export function privateRoomNameRefusal(name: string, liveNames: Iterable<string>): string | null {
	const key = name.toLowerCase();
	for (const live of liveNames) {
		if (live.toLowerCase() === key) return joinPrivateRoomTaken(name);
	}
	return null;
}

/** What `/join` does with its argument: take up a room link, or enter a room
 * by name. Null when the field is empty. Never "the room I am in": a join is
 * a destination. The schema is the one definition: the type and the
 * validator both derive from it. */
const AskedJoinSchema = z.discriminatedUnion("kind", [
	z.object({ kind: z.literal("link"), link: z.string(), label: z.string() }),
	z.object({ kind: z.literal("name"), name: z.string() }),
]);
type AskedJoin = z.infer<typeof AskedJoinSchema>;

export function askedJoin(asked: string): AskedJoin | null {
	const encoded = applicationModule().readRoomJoin(asked);
	if (encoded == null) return null;
	// A projection without the join shape is not a join, the same refusal the
	// reader gives text that holds no destination.
	const parsed = z.safeParse(AskedJoinSchema, JSON.parse(encoded));
	return parsed.success ? parsed.data : null;
}

/** A room link typed into a join, and what to call the room it opens.
 *
 * The address field is the natural place to paste an `ocapn://` string, and a
 * `/link` sturdyref belongs there even though it is not a directory address.
 * A paste into the room field is the same link in the wrong box. Null when
 * neither field is a link, so the ordinary name-on-a-directory join applies.
 * An empty label is not "a room": the live room still has a name, and redeem
 * asks it. */
export function typedRoomLink(address: string, room: string): { link: string; label: string } | null {
	const loc = address.trim();
	const roomLink = room.trim();
	if (looksLikeRoomLink(loc)) return { link: loc, label: room };
	if (looksLikeRoomLink(roomLink)) return { link: roomLink, label: "" };
	return null;
}

/** What a refused join is called. */
export function refusedJoinName({ room, asked }: RefusedJoin): string {
	return asked === null || !("destination" in asked) ? room : joinName(asked.destination);
}

/** What a join is called when it is refused: the room it names, or the name its
 * link was given, if any. The link itself is never said. */
export function joinName({ address, room }: Pick<RoomDestination, "address" | "room">): string {
	const linked = typedRoomLink(address, room);
	return linked === null ? room : linked.label.trim() || refusedRoomLink;
}

/** What a submitted join names as its room: the label typed alongside a
 * pasted link, nothing for a link still wearing a remembered name, or the
 * room field itself, defaulting when empty. A remembered room name is from a
 * previous join, not a name for this link. */
function submittedRoomName(
	linked: { link: string; label: string } | null,
	typedRoom: string,
	roomFrom: Firmness,
): string {
	if (linked === null) return typedRoom || JOIN_DEFAULT_ROOM;
	return roomFrom === "edited" || roomFrom === "named" ? linked.label : "";
}

export interface RoomDestination {
	room: string;
	address: string;
	hidden?: boolean;
	policy?: RoomPolicy;
}

/** The destination a submitted join acts on. A room link stays authority,
 * and a fixed room already answers to its name: both carry their own
 * standing, which this session is not the one that sets. Only an open choice
 * carries the card's preset into the act. A typed address keeps its route
 * even when the card already knows that directory. */
export function submittedRoomDestination(
	typedText: string,
	typedRoom: string,
	roomFrom: Firmness,
	fixed: boolean,
	roomPreset: RoomPreset,
): RoomDestination {
	const address = typedText.trim();
	const linked = typedRoomLink(address, typedRoom);
	const room = submittedRoomName(linked, typedRoom, roomFrom);
	if (linked !== null || fixed) {
		return { room, address: linked?.link ?? address, hidden: false, policy: undefined };
	}
	return { room, address, hidden: roomPreset === "private", policy: policyForRoomPreset(roomPreset) };
}

/** One submitted join, classified before either the local or attached owner
 * performs it. A room sturdyref remains authority. It never falls through to
 * the directory-address path merely because that owner is remote. */
type JoinDestinationPlan =
	| { kind: "room-link"; link: string; label: string; directory: DirId; address: string }
	| { kind: "directory"; room: string; address: string; policy: RoomPolicy };
type RoomLinkDestination = Extract<JoinDestinationPlan, { kind: "room-link" }>;

/** Whether a room this join makes would be private. */
export function asksPrivate({ hidden, policy }: RoomDestination): boolean {
	return hidden === true || policy?.visibility === "secret";
}

export function planJoinDestination(destination: RoomDestination): JoinDestinationPlan {
	const linked = typedRoomLink(destination.address, destination.room);
	if (linked === null) {
		return {
			kind: "directory",
			room: destination.room,
			address: destination.address,
			policy: destination.policy ?? (destination.hidden === true ? privateRoomPolicy() : openRoomPolicy()),
		};
	}
	const planned = roomLinkDestination(linked.link, linked.label);
	if (planned === null) throw new LocalRefusal("not-room-entry");
	return planned;
}

/** Resolve the directory a room sturdyref names without consulting any page
 * state. The authority excludes route hints. The address retains them for the
 * owner that may have to dial it. */
export function roomLinkDestination(
	link: string,
	label: string,
): RoomLinkDestination | null {
	const exact = link.trim();
	const route = inspectCapability(exact);
	if (route == null) return null;
	return {
		kind: "room-link",
		link: exact,
		label,
		directory: dirId(route.authority),
		address: route.address,
	};
}

/** Empty and this page's own address are one destination: the field that means
 * "here" stays empty, so a paste of the home address does not become a second
 * way to say the same thing. */
export function thisDirectoryAddress(
	value: string,
	context: DirectoryDestinationContext,
	typedAs: DirId | null = null,
): string {
	const typed = value.trim();
	if (typed === "") return "";
	if (looksLikeRoomLink(typed)) return value;
	const defaultDirectory = context.defaultDirectory;
	if (
		defaultDirectory != null &&
		(typed === defaultDirectory.address || typedAs === defaultDirectory.id)
	) return "";
	return value;
}

/** What to call the directory an address field is aimed at.
 *
 * The card's opening line and the rail panel's line ask the same question about
 * the same field, so both read this. The answer is by identity, `typedAs` is
 * what the text resolves to, so a hinted route and a bare authority are one
 * destination. `hereWord` is what the sentence being written calls the
 * directory an empty field means. */
export function destinationName(
	address: string,
	typedAs: DirId | null,
	context: DirectoryDestinationContext,
	hereWord: string,
): string {
	if (thisDirectoryAddress(address, context, typedAs) === "") {
		// With no directory of its own, the page has no "here" to name.
		return context.defaultDirectory != null ? hereWord : noDirectoryName;
	}
	return typedAs != null ? directoryName(typedAs, context.home) : "that directory";
}

/** The mark the card wears: `unknown` while its act is to connect, and
 * otherwise the directory's own, or home's teal where the rail shows none.
 * Absent when the card is aimed at no directory. */
export function joinMark(
	act: JoinAct,
	directory: DirId | null,
	dirs: ReadonlyMap<DirId, DirView>,
	context: DirectoryDestinationContext,
): string | undefined {
	if (act === "connect") return "unknown";
	return directory == null ? undefined : dirMarkIn(directory, context.home, dirs) ?? "home";
}

/** Every field of the card, each with the evidence behind it, and how the
 * reader got here. The source rides along because a caption is only accurate
 * beside it: the same firmness means something different when the reader
 * pressed a control from when a link decided. */
export interface JoinAnswers {
	source: Source;
	room: Answer<string>;
	address: Answer<string>;
	nick: Answer<string>;
	roomPreset: Answer<RoomPreset>;
}

/** What the card shows, given how the reader got in front of it.
 *
 * The order is `intent.ts`'s and is not repeated here. What this adds is which
 * tiers each field has: a room and address are worth offering back from a past
 * visit. A nickname is not. Its successful outcome belongs to the connected
 * directory and supplies the empty field's offer. Treating that outcome as a
 * new exact answer would make clearing a prefill reveal the same text as its
 * placeholder. A lock is not remembered either. A private room is minted for
 * good on submit, so a lock quietly remembered from last week would mint one
 * nobody asked for. */
export function joinAnswers(
	act: Act,
	edits: Edits,
	memory: Remembered,
	context: DirectoryDestinationContext,
): JoinAnswers {
	const mine = current(edits, act);
	return {
		source: act.source,
		room: settle(mine.room, act.room, keepable(memory.room, JOIN_DEFAULT_ROOM), ""),
		address: addressAnswer(mine.address, act.address, memory.address, context),
		nick: settle(mine.nick, act.nick, undefined, ""),
		roomPreset: settle(mine.roomPreset, act.roomPreset, undefined, "open"),
	};
}

/** Both naming surfaces offer rooms only from the draft's actual destination. */
export function joinRoomOffers(
	address: string,
	room: string,
	dirs: ReadonlyMap<DirId, DirView>,
	context: DirectoryDestinationContext,
	directoryOf: (address: string) => DirId | null,
): string[] {
	if (typedRoomLink(address, room) != null) return [];
	const typed = address.trim();
	const target = typed === "" ? context.defaultDirectory?.id ?? context.home : directoryOf(typed);
	return target == null ? [] : liveRoomNames(dirs.get(target)?.liveRooms ?? new Map());
}

/** The nickname an empty join field means for the directory it is aimed at.
 * A connected directory supplies its granted name, and any other held one the
 * name chosen there. A directory with neither gets the application's guest
 * offer. Presentation and submission share this answer. */
export function suggestedJoinNick(
	address: string,
	dirs: ReadonlyMap<DirId, DirView>,
	context: DirectoryDestinationContext,
	directoryOf: (address: string) => DirId | null,
): string {
	const typed = address.trim();
	// An attached session may not call any directory `home`, while still having
	// a default directory whose address the empty field means. That directory is
	// the destination authority in both cases; `home` is the fallback only for a
	// session without a separately identified default.
	const target = typed === "" ? context.defaultDirectory?.id ?? context.home : directoryOf(typed);
	const directory = target == null ? undefined : dirs.get(target);
	return (directory?.session === "connected" && directory.nick) || directory?.requestedNick || JOIN_DEFAULT_NICK;
}

/** The room identity a join draft names, if its directory can be resolved. */
export function joinNickTarget(
	address: string,
	room: string,
	context: DirectoryDestinationContext,
	directoryOf: (address: string) => DirId | null,
): JoinNickTarget | null {
	const linked = typedRoomLink(address, room);
	if (linked !== null) {
		const destination = roomLinkDestination(linked.link, linked.label);
		return destination === null
			? null
			: { directory: destination.directory, link: destination.link, room: destination.label };
	}
	const typed = address.trim();
	const directory = typed === "" ? context.defaultDirectory?.id ?? context.home : directoryOf(typed);
	return directory === null ? null : { directory, link: null, room: room || JOIN_DEFAULT_ROOM };
}

/** The room a join asks for, as its refusals are filed: the name exactly as
 * typed, which is the one the room is made under. A room link is told
 * apart by the link itself, because another room may hold the name it gives. */
export function askedRoom({ address, room }: Pick<RoomDestination, "address" | "room">): string {
	const linked = typedRoomLink(address, room);
	return linked === null ? room : linked.link;
}

/** Where a submitted join's refusals are filed. */
export function joinRefusalTarget(
	destination: Pick<RoomDestination, "address" | "room">,
	context: DirectoryDestinationContext,
	directoryOf: (address: string) => DirId | null,
): { directory: string; room: string } {
	const target = joinNickTarget(destination.address, destination.room, context, directoryOf);
	return { directory: target?.directory ?? context.home ?? "", room: askedRoom(destination) };
}

/** The empty field offers this page's own directory. A reader's edit stays
 * verbatim, including an explicit route to that directory.
 *
 * Normalize offered addresses before weighing them so an act that implies home
 * beats a remembered foreign address. An empty address from the act is an
 * answer, while an empty memory offers nothing. */
function addressAnswer(
	edited: string | undefined,
	given: Given<string> | undefined,
	memory: string,
	context: DirectoryDestinationContext,
): Answer<string> {
	const here = (value: string) => thisDirectoryAddress(value, context, directoryId(value.trim()));
	return settle(
		edited,
		given === undefined ? undefined : { value: here(given.value), firmness: given.firmness },
		keepable(here(memory), ""),
		"",
	);
}

/** What pressing the card's one button does. Reaching a directory that is
 * already on its way is the same offer as reaching one that is not: the open
 * runs once per directory and a second ask waits on the first, so the card
 * does not need a state for a wait nobody has to sit out. */
type JoinAct = "connect" | "create" | "join";

/** What the world says about what the reader asked for.
 *
 * The answers above are intent and outlive everything: nothing here is ever
 * written back into them. A reader who chose moderated and then pointed at a
 * directory that already holds the name sees that room's own standing, and
 * still has their own the moment they point somewhere else. Resolving on every
 * render rather than remembering is what makes that true, and is why the card
 * and the rail cannot show two different answers to one question. */
export interface JoinResolution {
	/** The standing to show: the room's own where one answers, the reader's own
	 * where none does. */
	readonly standing: RoomPreset;
	/** Whether that standing is the room's own rather than a choice. Both the
	 * card and the rail draw one control for one question, so the answer is
	 * here rather than spelled at each of them, where the two would drift. An
	 * unreached directory does not fix it: the act still sends the choice and
	 * the room is still made with it, so taking the control away there would
	 * claim an authority nothing exercised. */
	readonly fixed: boolean;
	readonly act: JoinAct;
}

/** Only a reached directory has a listing that a name can be absent from. */
function reached(view: DirView | undefined): boolean {
	return view !== undefined && view.session === "connected";
}

export function resolveJoin(
	answers: JoinAnswers,
	dirs: ReadonlyMap<DirId, DirView>,
	context: DirectoryDestinationContext,
	directoryOf: (address: string) => DirId | null,
): JoinResolution {
	const wanted = answers.room.value.trim();
	const intended = answers.roomPreset.value;
	const typed = answers.address.value.trim();
	const dir = typed !== "" ? directoryOf(typed) : context.defaultDirectory?.id ?? null;
	const view = dir == null ? undefined : dirs.get(dir);
	// A pasted room link carries its own way in. No directory listing decides
	// anything about it, so neither phase nor standing is in question.
	if (typedRoomLink(answers.address.value, answers.room.value) !== null) {
		return { standing: intended, fixed: false, act: "join" };
	}
	// A room can be named straight away on this server's own directory, which
	// the join connects on its way, unless the server is away, and on a home
	// still on its way. Any other directory is connected first, because a room
	// asked of it would only wait.
	if (!reached(view)) {
		const opens = dir == null
			? typed === ""
			: dir === context.served?.id
			? !context.serverAway
			: dir === context.home && view?.session !== "disconnected";
		return { standing: intended, fixed: false, act: opens ? "join" : "connect" };
	}
	const existing = wanted === ""
		? undefined
		: [...(view?.liveRooms.values() ?? [])].find((live) => live.name === wanted);
	return {
		standing: existing === undefined ? intended : standingOffered(existing.offers),
		fixed: existing !== undefined,
		// An empty field is not an offer to make anything.
		act: existing !== undefined || wanted === "" ? "join" : "create",
	};
}

/** The card, saying what it is for.
 *
 * A card reached by following an address is answering that address, and a card
 * opened from the rail is answering nothing in particular. Those are different
 * cards, and the one place a card explains itself is its opening line, so that
 * is where the difference is said, once, in a sentence, rather than as a note
 * beside every field that happens to be filled.
 *
 * Saying it per field was the first attempt and it was worse in two ways. It
 * repeated one idea three times, loudest exactly when the reader had the most
 * to read, and it left this paragraph claiming the card was for naming a room
 * in this page's directory while the fields underneath said it was for a
 * particular room somewhere else. One statement cannot contradict itself.
 *
 * `where` is the destination in the words the rest of the page uses for a
 * directory, resolved by the caller because naming one takes the directories
 * this tab holds and this module answers without them. */
export function joinLead(answers: JoinAnswers, where: string): string {
	return aimedAt(answers, where) ?? joinLeadPlain;
}

/** What this card is a gate on, when it is a gate on anything.
 *
 * A link names a destination the reader has not necessarily seen yet, so it
 * speaks up. A press that already named the room does too: the card is then a
 * gate on that room, and the missing answer is the name. What this browser
 * merely remembers is an offer, and describing an offer as though it were a
 * destination is how the card would start sounding certain about a guess.
 * Which is why an offer answers null here and takes the plain lead. */
function aimedAt(answers: JoinAnswers, where: string): string | null {
	if (typedRoomLink(answers.address.value, answers.room.value) !== null) return joinLeadLink;
	if (answers.source === "link") {
		if (answers.room.from === "named") return joinLeadNamedRoom(answers.room.value, where);
		if (answers.address.from === "named") return joinLeadNamedDirectory(where);
	}
	if (answers.source === "press" && answers.room.from === "named") {
		return joinLeadPressedRoom(answers.room.value, where);
	}
	return null;
}

/** Hint in an empty address field: this page's address, shortened so it reads
 * as a shape rather than as a value already typed. `address` is the shared
 * route every other surface hands out (`peer.dirAddress`), so the hint and the
 * copyable address name the same thing. Null when the page has no home
 * directory yet. */
export function joinAddressPlaceholder(address: string | null): string {
	if (address == null) return JOIN_ADDRESS_SHAPE;
	let typed = address.trim();
	if (typed === "") return JOIN_ADDRESS_SHAPE;
	// Preserve the shared route reader's TCP host:port display form.
	typed = inspectDirectory(typed)?.address ?? typed;
	return shortenAddress(typed);
}

function shortenAddress(address: string): string {
	const bare = address.split("?")[0];
	const schemeAt = bare.indexOf("://");
	if (schemeAt < 0) return bare;
	const scheme = bare.slice(0, schemeAt + 3);
	const authority = bare.slice(schemeAt + 3).split("/")[0];
	const dot = authority.lastIndexOf(".");
	const designator = dot < 0 ? authority : authority.slice(0, dot);
	const transport = dot < 0 ? "" : authority.slice(dot);
	if (designator.length <= 12) return scheme + authority;
	return scheme + designator.slice(0, 4) + "…" + designator.slice(-6) + transport;
}
