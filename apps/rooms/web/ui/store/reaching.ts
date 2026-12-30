// Filing what the reader meant, and answering the card from it.
//
// A value reaches the join card three ways, and they are not
// interchangeable. `reach` is somebody arriving at the card and how they got
// there; `editJoin` is them changing an answer while they are in front of it;
// `remember` is a join having worked. Nothing else may write these
// fields, so one surface cannot leave a value behind for the next one to find.
// The model itself is `intent.ts`, and what the card does
// with it is `joining.ts`.

import { current, type Reach } from "../intent.ts";
import type { RoomPreset } from "../room_policy.ts";
import {
	type DirectoryDestinationContext,
	JOIN_DEFAULT_ROOM,
	type JoinAnswers,
	joinAnswers,
	type RoomDestination,
	typedRoomLink,
} from "../joining.ts";
import { clearConv, showJoinCard } from "./chrome.ts";
import type { PageProjection, State } from "./projection.ts";

/** Somebody has arrived at the join card, and this is how.
 *
 * Every act supersedes the one before it, including anything the reader had
 * typed under it: reaching for a different room is a different question, and
 * an answer to the last one is not an answer to this one. A press that names
 * only a directory asks where, so the typed room and nickname still answer.
 *
 * The application moving the reader here by itself files nothing. A directory
 * going away, or landing on the card after leaving the last room, is not
 * somebody asking for anything, so the last real act keeps standing and
 * whatever the reader had typed stays where they left it. */
function reach(projection: PageProjection, act: Reach): void {
	const { reaching, edits } = projection.get();
	const seq = reaching.seq + 1;
	const next = { ...act, seq };
	const typed = current(edits, reaching);
	// Following the same link back asks the same question, so what was typed
	// under it still answers. A join that worked has spent its answers.
	const again = act.source === "link" && (typed.room || typed.address || typed.nick) &&
		JSON.stringify(next) === JSON.stringify({ ...reaching, seq });
	const elsewhere = act.source === "press" && act.room == null;
	projection.set({
		reaching: next,
		edits: again ? { ...typed, seq } : elsewhere
			? {
				seq,
				...(typed.room && { room: typed.room, roomPreset: typed.roomPreset }),
				...(typed.nick && { nick: typed.nick }),
			}
			: edits,
	});
}

/** File an act and put the card up as its answer.
 *
 * What "put it up" means depends on how the reader got here, and the source is
 * the whole of the difference. A press was made through whatever the phone had
 * open and means to leave it, so the list screen and the roster sheet go. A
 * link decides where the reader is standing and nothing else, so the furniture
 * stays exactly as they left it. */
export function showJoinFor(projection: PageProjection, act: Reach): void {
	reach(projection, act);
	if (act.source === "press") showJoinCard(projection);
	else clearConv(projection);
}

/** The reader changing an answer, which counts against the act they are
 * answering. */
export function editJoin(projection: PageProjection, patch: {
	room?: string;
	address?: string;
	nick?: string;
	roomPreset?: RoomPreset;
}): void {
	// Over what the reader has already said *about this act*, not over whatever
	// the last one left behind. Filing an act does not clear overrides: the act
	// they belong to is what makes them apply, and reading through `current` is
	// the one place that is decided. Spreading `projection.get().edits` raw here would have
	// been a second answer to the same question, and the wrong one: an override
	// the reader made two rooms ago would ride back in the moment they touched
	// any other field.
	const state = projection.get();
	projection.set({ edits: { ...current(state.edits, state.reaching), ...patch } });
}

/** The answers a join that worked leaves behind. What was typed for it is
 * spent, and the card offers it back as remembered. So is the lock: left
 * pressed, the next name typed would make a private room nobody asked for. */
export const SPENT_JOIN = { room: undefined, address: undefined, nick: "", roomPreset: "open" } as const;

/** Watch the card's answers as they stand now. The check says whether they are
 * still the ones a join was asked with. */
export function joinAnswersStanding(projection: PageProjection): () => boolean {
	const { edits, reaching } = projection.get();
	return () => projection.get().edits === edits && projection.get().reaching === reaching;
}

/** A join worked away from the card. Its answers there are spent, unless the
 * reader has since typed another. */
export function joinSpent(projection: PageProjection, asked: Pick<RoomDestination, "address" | "room">): void {
	const { room, address } = answers(projection);
	const linked = typedRoomLink(address.value, room.value);
	const same = linked === null
		? (room.value.trim() || JOIN_DEFAULT_ROOM) === (asked.room.trim() || JOIN_DEFAULT_ROOM) &&
			address.value.trim() === asked.address.trim()
		: linked.link === asked.address;
	if (same) editJoin(projection, SPENT_JOIN);
}

/** What this browser should offer next time, written when a join has actually
 * worked.
 *
 * On success rather than on every keystroke, because an address typed halfway
 * and abandoned is not something the reader did, and offering it back would
 * present it as though it were. */
export function remember(projection: PageProjection, patch: { room?: string; address?: string; nick?: string }): void {
	const was = projection.get().remembered;
	const next = { ...was, ...patch };
	// A reader re-entering the room they always enter is the ordinary case, and
	// it changes nothing here. Saying so anyway would replace the object every
	// other surface resolves against and redraw the page for it.
	if (next.room === was.room && next.address === was.address && next.nick === was.nick) return;
	projection.set({ remembered: next });
}

/** The join card stops offering an address `left` says its reader has left,
 * whether typed, named by the act, or remembered. */
export function forgetAddress(projection: PageProjection, left: (address: string) => boolean): void {
	const { reaching, edits, remembered } = projection.get();
	projection.set({
		...(left(reaching.address?.value ?? "") && { reaching: { ...reaching, address: undefined } }),
		...(left(edits.address ?? "") && { edits: { ...edits, address: undefined } }),
		...(left(remembered.address) && { remembered: { ...remembered, address: "" } }),
	});
}

/** What the join card shows, and the evidence behind each field. */
export function answers(
	projection: PageProjection,
	snapshot: Readonly<Pick<State, "homeDirectory" | "reaching" | "edits" | "remembered">> = projection.get(),
	context: DirectoryDestinationContext = {
		home: snapshot.homeDirectory,
		defaultDirectory: null,
		served: null,
		serverAway: false,
	},
): JoinAnswers {
	return joinAnswers(snapshot.reaching, snapshot.edits, snapshot.remembered, context);
}
