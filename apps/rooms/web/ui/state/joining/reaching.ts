// Filing what the reader meant, and answering the card from it.
//
// A value reaches the join card three ways, and they are not
// interchangeable. `reach` is somebody arriving at the card and how they got
// there; `editJoin` is them changing an answer while they are in front of it;
// `remember` is a join having worked. Nothing else may write these
// fields, so one surface cannot leave a value behind for the next one to find.
// The model itself is `intent.ts`, and what the card does
// with it is `joining.ts`.

import { current, type Reach } from "./intent.ts";
import type { RoomPreset } from "../../../../lib/room/policy.ts";
import { JOIN_DEFAULT_ROOM, type JoinAnswers, joinAnswers, type RoomDestination, typedRoomLink } from "./joining.ts";
import { clearConv, showJoinCard } from "../view/chrome.ts";
import type { RoomsStore } from "../store.ts";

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
function reach(store: RoomsStore, act: Reach): void {
	const { reaching, edits } = store.get();
	const seq = reaching.seq + 1;
	const next = { ...act, seq };
	const typed = current(edits, reaching);
	// Following the same link back asks the same question, so what was typed
	// under it still answers. A join that worked has spent its answers.
	const again = act.source === "link" && (typed.room || typed.address || typed.nick) &&
		JSON.stringify(next) === JSON.stringify({ ...reaching, seq });
	const elsewhere = act.source === "press" && act.room == null;
	store.set({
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
export function showJoinFor(store: RoomsStore, act: Reach): void {
	reach(store, act);
	if (act.source === "press") showJoinCard(store);
	else clearConv(store);
}

/** The reader changing an answer, which counts against the act they are
 * answering. */
export function editJoin(store: RoomsStore, patch: {
	room?: string;
	address?: string;
	nick?: string;
	roomPreset?: RoomPreset;
}): void {
	// Over what the reader has already said *about this act*, not over whatever
	// the last one left behind. Filing an act does not clear overrides: the act
	// they belong to is what makes them apply, and reading through `current` is
	// the one place that is decided. Spreading `store.get().edits` raw here would have
	// been a second answer to the same question, and the wrong one: an override
	// the reader made two rooms ago would ride back in the moment they touched
	// any other field.
	const state = store.get();
	store.set({ edits: { ...current(state.edits, state.reaching), ...patch } });
}

/** The answers a join that worked leaves behind. What was typed for it is
 * spent, and the card offers it back as remembered. So is the lock: left
 * pressed, the next name typed would make a private room nobody asked for. */
export const SPENT_JOIN = { room: undefined, address: undefined, nick: undefined, roomPreset: "open" } as const;

/** Watch the card's answers as they stand now. The check says whether they are
 * still the ones a join was asked with. */
export function joinAnswersStanding(store: RoomsStore): () => boolean {
	const { edits, reaching } = store.get();
	return () => store.get().edits === edits && store.get().reaching === reaching;
}

/** A join worked away from the card. Its answers there are spent, unless the
 * reader has since typed another. */
export function joinSpent(store: RoomsStore, asked: Pick<RoomDestination, "address" | "room">): void {
	const { room, address } = answers(store);
	const linked = typedRoomLink(address.value, room.value);
	const same = linked === null
		? (room.value.trim() || JOIN_DEFAULT_ROOM) === (asked.room.trim() || JOIN_DEFAULT_ROOM) &&
			address.value.trim() === asked.address.trim()
		: linked.link === asked.address;
	if (same) editJoin(store, SPENT_JOIN);
}

/** What this browser should offer next time, written when a join has actually
 * worked.
 *
 * On success rather than on every keystroke, because an address typed halfway
 * and abandoned is not something the reader did, and offering it back would
 * present it as though it were. */
export function remember(store: RoomsStore, patch: { room?: string; address?: string; nick?: string }): void {
	const was = store.get().remembered;
	const next = { ...was, ...patch };
	// A reader re-entering the room they always enter is the ordinary case, and
	// it changes nothing here. Saying so anyway would replace the object every
	// other surface resolves against and redraw the page for it.
	if (next.room === was.room && next.address === was.address && next.nick === was.nick) return;
	store.set({ remembered: next });
}

/** The join card stops offering an address `left` says its reader has left,
 * whether typed, named by the act, or remembered. */
export function forgetAddress(store: RoomsStore, left: (address: string) => boolean): void {
	const { reaching, edits, remembered } = store.get();
	store.set({
		...(left(reaching.address?.value ?? "") && { reaching: { ...reaching, address: undefined } }),
		...(left(edits.address ?? "") && { edits: { ...edits, address: undefined } }),
		...(left(remembered.address) && { remembered: { ...remembered, address: "" } }),
	});
}

/** What the reader has asked the join card for, away from the card itself. */
export function answers(store: RoomsStore): JoinAnswers {
	const { homeDirectory, reaching, edits, remembered } = store.get();
	return joinAnswers(reaching, edits, remembered, {
		home: homeDirectory,
		defaultDirectory: null,
		served: null,
		serverAway: false,
	});
}
