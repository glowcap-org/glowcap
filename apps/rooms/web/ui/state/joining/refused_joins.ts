// The joins this page was refused, each kept with what it asked for so it can be
// asked for again.
import type { JoinName } from "./join_nick.ts";
import { dirId } from "../../rust/directory_id.ts";
import { ROOM_EXISTS, roomsErrorIn } from "../../../../lib/error_codes.ts";
import { LocalRefusal } from "../../../../lib/text/failure.ts";
import {
	type ActionRefusal,
	activeRefusal,
	clearRefusal,
	dismissRefusal,
	type JoinTarget,
	MAX_ACTION_REFUSALS,
	remaining,
	rememberRefusal,
	without,
} from "../action_refusals.ts";
import type { RoomsStore, State } from "../store.ts";
import { asksPrivate, type RoomDestination } from "./joining.ts";
import type { RoomPolicy } from "../../../../lib/room/policy.ts";

/** A join as it was asked for, so a retry repeats it: by its link, with its
 * nickname, and with the access of a room it creates. */
export interface AskedJoin {
	readonly destination: RoomDestination;
	readonly nick: JoinName;
}

/** A room to make under the access chosen for it, from the sidebar's field. */
export interface AskedRoom {
	readonly policy: RoomPolicy;
}

/** A join the reader asked for that was refused. Kept apart from the wait it
 * met, which a whole directory shares and any report can renew: only landing
 * it, asking for that room again, dismissing it or leaving the room moves it. */
export interface RefusedJoin extends JoinTarget {
	/** The join that asked, or null for a room picked by its name alone. */
	readonly asked: AskedJoin | AskedRoom | null;
	/** Why it was refused last. */
	readonly text: string;
	/** The nickname the directory held then, so a retry leaves a later one be. */
	readonly heldNick: string;
}

export function joinRefusalKeys(directory: string, room: string): readonly string[] {
	return ["join:" + directory, "join:" + JSON.stringify([directory, room.toLowerCase()])];
}

/** What tells one refused join from another. */
export function refusedJoinKey(directory: string, room: string): string {
	return joinRefusalKeys(directory, room)[1];
}

/** File a refused join as the latest. */
function fileRefusedJoin(store: RoomsStore, join: RefusedJoin): void {
	const key = refusedJoinKey(join.directory, join.room);
	const next = without(store.get().refusedJoins, key);
	if (next.size >= MAX_ACTION_REFUSALS) next.delete(next.keys().next().value!);
	store.set({ refusedJoins: next.set(key, join) });
}

/** Keep a join that failed for another reason than its directory's admission,
 * so it can be asked for again. */
export function keepRefusedJoin(
	store: RoomsStore,
	{ directory, room, asked, text }: Omit<RefusedJoin, "heldNick">,
): void {
	fileRefusedJoin(store, { directory, room, asked, text, heldNick: nickHeld(store, directory) });
}

/** The nickname a directory holds for this page now, or "" for none. */
export function nickHeld(store: RoomsStore, directory: string): string {
	return store.get().dirs.get(dirId(directory))?.nick ?? "";
}

/** The refused joins still to be answered, oldest first. A room held since says
 * its own standing. */
export function standingRefusedJoins(
	{ refusedJoins, convs }: Pick<State, "refusedJoins" | "convs">,
): readonly RefusedJoin[] {
	if (refusedJoins.size === 0) return [];
	// Index each held room once, rather than searching them all per refusal.
	const held = new Set<string>();
	for (const conv of convs.values()) if (conv.type === "room") held.add(refusedJoinKey(conv.dir, conv.id));
	return [...refusedJoins].filter(([key]) => !held.has(key)).map(([, join]) => join);
}

/** The refused join to `room` still to be answered, if there is one. */
export function standingRefusedJoin(
	state: Pick<State, "refusedJoins" | "convs">,
	directory: string,
	room: string,
): RefusedJoin | undefined {
	const key = refusedJoinKey(directory, room);
	return standingRefusedJoins(state).find((join) => refusedJoinKey(join.directory, join.room) === key);
}

/** A join kept from before gives way to this one, so a retry asks for what the
 * reader asked for last. */
export function refusedAgain(store: RoomsStore, join: Omit<RefusedJoin, "heldNick">): void {
	if (standingRefusedJoin(store.get(), join.directory, join.room) != null) keepRefusedJoin(store, join);
}

/** A join landed, so nothing said of that room stands. A wait the whole
 * directory shares stands until it runs out. */
export function joinLanded(store: RoomsStore, directory: string, room: string): void {
	dropRefusedJoin(store, directory, room);
	clearRefusal(store, refusedJoinKey(directory, room));
	waitOver(store, directory);
}

/** Forget a refused join the reader is done with. */
export function dropRefusedJoin(store: RoomsStore, directory: string, room: string): void {
	const key = refusedJoinKey(directory, room);
	if (!store.get().refusedJoins.has(key)) return;
	store.set({ refusedJoins: without(store.get().refusedJoins, key) });
}

/** Forget every refused join on a directory the reader left. */
export function dropRefusedJoins(store: RoomsStore, directory: string): void {
	const before = store.get().refusedJoins;
	const kept = [...before].filter(([, join]) => join.directory !== directory);
	if (kept.length !== before.size) store.set({ refusedJoins: new Map(kept) });
}

/** A directory answered, so a wait it asked for that has run out says nothing
 * more. One still running stands. */
export function waitOver(store: RoomsStore, directory: string): void {
	const [key] = joinRefusalKeys(directory, "");
	if (remaining(store.get().actionRefusals.get(key)) === 0) clearRefusal(store, key);
}

/** The reader puts a refused join away. A wait it met still stands. */
export function dismissRefusedJoin(store: RoomsStore, { directory, room }: JoinTarget): void {
	dropRefusedJoin(store, directory, room);
	for (const key of joinRefusalKeys(directory, room)) dismissRefusal(store, key);
}

/** Remember the wait a join met, and with `asked` the join itself, so it can
 * be asked for again. A background report has no join to remember. */
export function rememberJoinRefusal(
	store: RoomsStore,
	directory: string,
	room: string,
	error: unknown,
	asked?: RefusedJoin["asked"],
): boolean {
	const typed = roomsErrorIn(error);
	const keys = joinRefusalKeys(directory, room);
	const key = typed?.retryScope === "room-join" ? keys[1] : keys[0];
	if (!rememberRefusal(store, key, error, { directory, room })) return false;
	if (asked !== undefined && room !== "") {
		const { text } = store.get().actionRefusals.get(key)!;
		keepRefusedJoin(store, { directory, room, asked, text });
	}
	return true;
}

/** The wait that still holds a join to `room`, now said there and kept with
 * `asked` to try again. Undefined when nothing holds it. */
export function joinHeld(
	store: RoomsStore,
	directory: string,
	room: string,
	asked?: RefusedJoin["asked"],
): ActionRefusal | undefined {
	const wait = activeRefusal(store.get().actionRefusals, joinRefusalKeys(directory, room));
	if (wait == null || remaining(wait) === 0) return undefined;
	rememberJoinRefusal(store, directory, room, wait.failure, asked);
	return wait;
}

/** Whether asking again for the room `error` kept from opening is no way to
 * it: the name is taken, or a `secret` room exists, or may, and asking could
 * make a second one. */
export function retryCannotHelp(secret: boolean, error: unknown): boolean {
	return roomsErrorIn(error)?.code === ROOM_EXISTS ||
		secret && (LocalRefusal.is(error, "room-made") || LocalRefusal.is(error, "room-unconfirmed"));
}

/** File a refused join with `text`, the reason as the page explains it. A room
 * to make is kept to retry whatever refused it, unless asking again is no way
 * to it. A join by name or link is kept by the wait it met. */
export function fileRefused(
	store: RoomsStore,
	{ directory, room, asked, text }: Omit<RefusedJoin, "heldNick">,
	error: unknown,
): void {
	const making = asked != null && "policy" in asked;
	const secret = asked != null && (making ? asked.policy.visibility === "secret" : asksPrivate(asked.destination));
	if (retryCannotHelp(secret, error)) return dropRefusedJoin(store, directory, room);
	if (rememberJoinRefusal(store, directory, room, error, asked)) return;
	(making ? keepRefusedJoin : refusedAgain)(store, { directory, room, asked, text });
}
