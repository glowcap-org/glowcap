// Inline completion for the composer: what the caret is in the middle of
// typing, and what could finish it. Pure functions of text and lists, with no
// DOM in sight, so the rules live under test rather than inside a component.
//
// Four sigils, one grammar. `@` completes a member, `#` a room, `:` an emoji,
// and `/` a composer command. A sigil only triggers at the start of the token
// under the caret, so `mail@host` and `10:30` stay plain text. `:` waits for one
// valid shortcode character, so a clause-ending colon or `:)` stays quiet.
// A command's argument completes without its sigil too: a listed room name
// after `/join`, a listed room this tab is in after `/link`, a person after
// `/msg`, `/invite`, `/kick`,
// `/whois`, `/ignore` or `/unignore`. Written out in full, that argument is
// the whole instruction, so its row hands Enter back to sending.

import { commandIn } from "../state/commands/commands.ts";
import { commandGrants, held, hereOf } from "../state/commands/catalog.ts";
import { MENTION_QUERY, ROOM_MENTIONS_OFFERED } from "./text.ts";
import { EMOJI_TABLE } from "./emoji.ts";
import type { Conv } from "../state/chat/conversation.ts";
import type { RoomMemberState } from "../../../lib/room/presence.ts";
import { memberProfileLabels } from "../../../lib/text/conversation.ts";
import { liveRoomNames, type LiveRooms } from "../state/rooms/directory.ts";
import { foreignName } from "../state/rooms/member_identity.ts";
import { applicationModule } from "../rust/application.ts";
import type { Command, CommandHere } from "../state/commands/types.ts";
import { MAX_ROOM_AUDIENCE } from "../../../lib/generated/application_data.ts";

/** A command as the composer lists it, a room's or an agent's. */
export type ListedCommand = Pick<Command, "name" | "summary" | "needsArgument">;

/** Roster snapshots are immutable. Validate each online name once per snapshot
 * while composing a command that keeps a list of members. */
const onlineNames = new WeakMap<ReadonlyMap<string, RoomMemberState>, readonly string[]>();
function addressableMembers(members: ReadonlyMap<string, RoomMemberState>): readonly string[] {
	const cached = onlineNames.get(members);
	if (cached) return cached;
	const names: string[] = [];
	for (const [name, member] of members) {
		if (member.online && applicationModule().roomAudienceName(name)) names.push(name);
	}
	onlineNames.set(members, names);
	return names;
}

type TriggerKind = "nick" | "room" | "emoji" | "command";

/** The completable token under the caret: which sigil, where it starts, and
 * the query typed so far (without the sigil). */
export interface Trigger {
	kind: TriggerKind;
	/** Index of the sigil in the text. Replacement spans [start, caret). */
	start: number;
	query: string;
	/** A name written without its sigil, so accepting it inserts none. */
	bare?: true;
	/** The argument of a command, as the registry declares it. A name written
	 * out in full here is the whole instruction. */
	argument?: true;
}

const NAME_QUERY = /^[\w-]*$/;
const EMOJI_QUERY = /^[a-z0-9_+-]+$/;

export function triggerAt(text: string, caret: number): Trigger | null {
	let start = caret;
	while (start > 0 && !/\s/.test(text[start - 1])) start--;
	if (start >= caret) return null;
	const sigil = text[start];
	const query = text.slice(start + 1, caret);
	if (sigil === "@" && MENTION_QUERY.test(query)) return { kind: "nick", start, query };
	if (sigil === "#" && NAME_QUERY.test(query)) return { kind: "room", start, query };
	if (sigil === "/" && NAME_QUERY.test(query)) return { kind: "command", start, query };
	if (sigil === ":" && query.length >= 1 && EMOJI_QUERY.test(query)) {
		return { kind: "emoji", start, query };
	}
	return null;
}

/** Ordinary mentions use the current conversation. Commands declare their own
 * targets: a directory contact to invite or message, or online room members
 * to keep mentioning. A saved list cannot contain the writer or duplicates. */
export function nickSource(
	trigger: Trigger | null,
	conv: Conv | null,
	targets: Command["targets"],
	draft: string,
	reachable: Iterable<string>,
	you: string,
	members: ReadonlyMap<string, RoomMemberState>,
): readonly string[] {
	if (trigger?.kind !== "nick" || conv === null) return [];
	if (targets === "room-members") {
		if (conv.type !== "room") return [];
		const selected = new Set<string>();
		for (const token of draft.matchAll(/\S+/g)) {
			if (token.index !== trigger.start && token[0].startsWith("@")) {
				selected.add(token[0].slice(1).toLowerCase());
			}
		}
		if (selected.size >= MAX_ROOM_AUDIENCE) return [];
		selected.add(you.toLowerCase());
		return addressableMembers(members).filter((name) => !selected.has(name.toLowerCase()));
	}
	if (targets === "reachable") {
		const mine = you.toLowerCase();
		return mine === "" ? [...reachable] : [...reachable].filter((name) => name.toLowerCase() !== mine);
	}
	if (conv.type !== "room") return conv.type === "dm" ? [conv.id] : [];
	// An attribution prefix is the room's bookkeeping, not part of a name anybody
	// goes by and not valid mention syntax, so it comes off. One visible spelling
	// also covers the rare collision where a Rooms member and a bridged one share
	// a name: `@alice` reaches the Rooms reader and crosses the bridge anyway, so
	// two identical rows would offer no distinct act.
	const names = new Set<string>();
	for (const name of members.keys()) names.add(foreignName(name, conv.bridge) ?? name);
	return [...names];
}

/** Which room names a `#` or a room argument completes against, here.
 *
 * `/link <room>` answers only for a listed room this tab is in, so it offers
 * those (`linkable`). Everything else that names a room, `/join` and a `#` in
 * a sentence, offers the directory's live list. */
export function roomSource(
	trigger: Trigger | null,
	draft: string,
	liveRooms: LiveRooms,
	linkable: readonly string[],
): readonly string[] {
	if (trigger?.kind !== "room") return [];
	if (trigger.argument === true && commandIn(draft)?.command.name === "link") return linkable;
	return liveRoomNames(liveRooms);
}

/** The argument of a command that takes a room or a person.
 *
 * `#lobby` still works, so does `lobby` without the hash, and `@alice` or
 * `alice` after `/kick` the same way. A command whose bare form means
 * something (`/link` is this room, `/ignore` lists) keeps the list down until
 * a name is started: taking Enter for a row would steal that send. One that
 * needs a destination offers the whole list on an empty argument. */
export function commandArgTrigger(text: string, caret: number): Trigger | null {
	const named = commandIn(text);
	const argument = named?.command.argument;
	if (named == null || argument == null) return null;
	const head = text.match(/^\/[\w-]+\s+/);
	if (head === null) return null;
	const start = head[0].length;
	if (caret < start) return null;
	const token = text.slice(start, caret);
	if (token.includes(" ") || token.includes("/") || token.includes(":")) return null;
	const kind = argument === "room" ? "room" : "nick";
	const sigil = kind === "room" ? "#" : "@";
	const shape = kind === "room" ? NAME_QUERY : MENTION_QUERY;
	if (token.startsWith(sigil)) {
		const query = token.slice(1);
		if (!shape.test(query)) return null;
		return { kind, start, query, argument: true };
	}
	if (!shape.test(token)) return null;
	if (token === "" && named.command.needsArgument !== true) return null;
	return { kind, start, query: token, bare: true, argument: true };
}

/** One row the list offers: what accepting it puts in the draft in place of
 * the trigger, and what the row shows. */
export interface Candidate {
	kind: TriggerKind;
	/** Replaces [trigger.start, caret). Names carry their sigil and a trailing
	 * space so typing flows on. An emoji is just its glyph. */
	insert: string;
	/** The row's own name: the command, the person, the room, the shortcode. What
	 * a reader is picking, and the half that never gives up room. */
	label: string;
	/** What that name is, said after it and quieter. A command's summary, or what
	 * a room-wide mention reaches. It gives up room first, because the beginning
	 * of a summary is the part that answers "which one is this". */
	hint?: string;
	/** The glyph an emoji row leads with. */
	glyph?: string;
	/** Whether Enter still belongs to the list rather than to sending.
	 *
	 * True for every row that has something left to offer: more of a name than
	 * is typed, or a command's argument. It goes false for a whole command that
	 * needs nothing after it, and for a command's argument written out in full,
	 * where the row is showing the reader what they have already written and
	 * taking their Enter for it would be a surprise. Tab accepts a row either
	 * way. */
	keepsEnter: boolean;
}

/** Where `query` sits in `hay`, as a rank: at the front, somewhere inside, or
 * nowhere. Lower sorts first, and `Infinity` means it does not match at all.
 *
 * Shared with the rail's own fields, so a name offered there is ordered the way
 * the composer would order it and a reader learns one behaviour. */
export function rank(hay: string, query: string): number {
	if (query === "") return 0;
	const at = hay.toLowerCase().indexOf(query);
	if (at < 0) return Infinity;
	return at === 0 ? 0 : 1;
}

/* How many answers a list offers.
 *
 * A command list offers all of them. There are a couple of dozen, the set is
 * this client's own and does not grow with use, and `/` on its own is how a
 * reader finds out what they can do here: cutting that to the first handful
 * answered the question with a third of the answer and gave no sign the rest
 * existed. What a conversation cannot run is already off the list, so the
 * length is the accurate one.
 *
 * The other lists are drawn from corpora nobody here bounds. There are a few
 * hundred emoji, and a room's roster is the room's to size, so those keep a
 * handful: a name or a glyph is something a reader is part-way through typing,
 * and ranking has the narrowing well in hand. */
const LIMITS: Readonly<Record<TriggerKind, number>> = {
	command: Number.MAX_SAFE_INTEGER,
	nick: 8,
	room: 8,
	emoji: 8,
};

const EMPTY_GRANTS: ReadonlySet<string> = new Set();

/** Lower is better; `Infinity` filters the row out. A prefix match beats a
 * substring match, and for emoji the code beats its keywords, so `:fir`
 * offers `fire` before anything that merely mentions it. */
export function completeCandidates(
	trigger: Trigger,
	sources: {
		nicks: readonly string[];
		/** Optional introductions published by members in this room. */
		roomMembers?: ReadonlyMap<string, RoomMemberState>;
		rooms: readonly string[];
		grants?: ReadonlySet<string>;
		here: CommandHere;
		/** What an `@` after the command in the draft completes against. Absent
		 * is a mention: somebody in this conversation, and in a room the room
		 * itself. `"reachable"` is a person to bring in, which is not a mention,
		 * so the room-wide names stay off that list. */
		targets?: Command["targets"];
		/** The commands of the agent a field in its session writes to. There,
		 * a slash that opens the line lists these in place of the room's. */
		agentCommands?: readonly ListedCommand[] | null;
	},
): Candidate[] {
	const query = trigger.query.toLowerCase();
	const scored: { score: number; candidate: Candidate }[] = [];
	const here = sources.here;
	if (trigger.kind === "command") {
		// What this conversation can actually run. The runner still knows every
		// name so a typed refusal stays precise; the list does not advertise one.
		// An agent reads a command only where its line opens.
		const agent = sources.agentCommands;
		const commands = agent == null ? held(sources.grants ?? EMPTY_GRANTS, here) : trigger.start === 0 ? agent : [];
		for (const command of commands) {
			const score = rank(command.name, query);
			if (score === Infinity) continue;
			scored.push({
				score,
				candidate: {
					kind: "command",
					insert: `/${command.name} `,
					label: `/${command.name}`,
					hint: command.summary,
					// Written in full and needing nothing more, this row has nothing to
					// add, so Enter goes back to sending. Half typed it still completes
					// the name, and a command that takes an argument still leaves the
					// reader at it.
					keepsEnter: command.needsArgument === true || query !== command.name.toLowerCase(),
				},
			});
		}
	} else if (trigger.kind === "emoji") {
		for (const entry of EMOJI_TABLE) {
			let score = rank(entry.code, query);
			for (const word of entry.keywords) {
				score = Math.min(score, rank(word, query) + 2);
			}
			if (score === Infinity) continue;
			scored.push({
				score,
				candidate: {
					kind: "emoji",
					insert: entry.glyph,
					label: `:${entry.code}:`,
					glyph: entry.glyph,
					keepsEnter: true,
				},
			});
		}
	} else {
		const sigil = trigger.bare === true ? "" : trigger.kind === "nick" ? "@" : "#";
		// The room's own names sit among the members, because that is where a
		// reader reaches for them. Labelled apart, though: calling everyone is not
		// the same act as calling one person, and the list should say so before the
		// message does.
		const named = trigger.kind === "nick"
			? [
				...sources.nicks.map((name) => ({ name, hint: undefined, after: false })),
				// Room-wide names are mention vocabulary: they address everyone here,
				// they are not people. A command that declares `targets` is naming a
				// person to act on (`/invite`, `/msg`) so they stay off that list.
				...(here === "room" && sources.targets == null
					? ROOM_MENTIONS_OFFERED.map((name) => ({
						name,
						hint: "everyone in this room",
						// Ranked behind the people. With nothing typed, `@` is nearly always
						// reaching for somebody, and a handful of room-wide names at the top
						// would push the members out of a list this short. Typing toward one
						// still brings it straight up, because then nobody else matches.
						after: true,
					}))
					: []),
			]
			: sources.rooms.map((name) => ({ name, hint: undefined, after: false }));
		for (const { name, hint, after } of named) {
			const profile = trigger.kind === "nick" && !after ? sources.roomMembers?.get(name)?.profile : undefined;
			const nameRank = rank(name, query);
			// A nickname match comes first. Someone who knows the job but not the
			// name can find the member by the introduction they shared in this room.
			const score = nameRank < Infinity || !profile
				? nameRank
				: 2 + Math.min(rank(memberProfileLabels[profile.kind], query), rank(profile.about, query));
			if (score === Infinity) continue;
			scored.push({
				score: score + (after ? 1 : 0),
				// A name is a word inside a sentence rather than an instruction, so
				// its row keeps Enter even when the name is written out: what follows
				// it is the rest of what the reader was saying. As a command's
				// argument it is the instruction, and written out in full the row
				// would only hand back what is already on screen, so Enter sends.
				candidate: {
					kind: trigger.kind,
					insert: `${sigil}${name} `,
					label: name,
					hint,
					keepsEnter: !((trigger.argument === true || sources.targets === "room-members") &&
						query === name.toLowerCase()),
				},
			});
		}
	}
	scored.sort((a, b) => a.score - b.score || a.candidate.label.localeCompare(b.candidate.label));
	return scored.slice(0, LIMITS[trigger.kind]).map(({ candidate }) => {
		const profile = candidate.kind === "nick" && !candidate.hint
			? sources.roomMembers?.get(candidate.label)?.profile
			: undefined;
		if (profile) {
			candidate.hint = [memberProfileLabels[profile.kind], profile.about].filter(Boolean).join(" · ") ||
				undefined;
		}
		return candidate;
	});
}

/** Whether a slash in a field lists commands. A conversation's own field lists
 * its room's or its directory's, and a field that writes to an agent's session
 * lists the agent's, when it offers some. */
export function slashListsCommands(agentCommands: readonly ListedCommand[] | null): boolean {
	return agentCommands == null || agentCommands.length > 0;
}

/** The completion list under this caret, or none while the token is dismissed. */
export function composerCandidates(
	trigger: Trigger | null,
	dismissedAt: number | null,
	conv: Conv | null,
	draft: string,
	reachable: Iterable<string>,
	you: string,
	members: ReadonlyMap<string, RoomMemberState>,
	/** What a `#` or a room argument completes against: `roomSource`'s answer. */
	rooms: readonly string[],
	/** The commands of the agent this field writes to in its session, or null
	 * for the conversation's own field, where a slash is a room command. */
	agentCommands: readonly ListedCommand[] | null = null,
): readonly Candidate[] {
	if (trigger === null || trigger.start === dismissedAt) return [];
	const targets = agentCommands == null ? commandIn(draft)?.command.targets : undefined;
	return completeCandidates(trigger, {
		nicks: nickSource(trigger, conv, targets, draft, reachable, you, members),
		roomMembers: conv?.type === "room" && (agentCommands != null || !draft.startsWith("/")) ? members : undefined,
		rooms,
		grants: commandGrants(conv),
		here: hereOf(conv),
		targets,
		agentCommands,
	});
}

/** The draft after accepting `candidate`, and where the caret lands in it. */
export function acceptCompletion(
	text: string,
	trigger: Trigger,
	caret: number,
	candidate: Candidate,
): { text: string; caret: number } {
	// A name's trailing space is there so typing flows on; when the draft
	// already continues with one, adding another would double it.
	const insert = candidate.insert.endsWith(" ") && text[caret] === " "
		? candidate.insert.slice(0, -1)
		: candidate.insert;
	const next = text.slice(0, trigger.start) + insert + text.slice(caret);
	return { text: next, caret: trigger.start + insert.length };
}
