// Refusal stays beside the action that caused it. A cooldown schedules no work:
// expiry only enables another explicit gesture. Each page owns its bounded map.
import { RoomsError, roomsErrorIn } from "../../lib/error_codes.ts";
import { refusalBesideCountdown, refusalText } from "../../lib/text/failure.ts";
import { dirId } from "./directory.ts";
import type { PageProjection, State } from "./store/projection.ts";
import type { RoomDestination } from "./joining.ts";
import type { RoomPolicy } from "./room_policy.ts";
import type { JoinNicknameIntent } from "./controller/session.ts";

/** Refusals one page keeps, oldest dropped first. */
const MAX_ACTION_REFUSALS = 512;

/** A join as it was asked for, so a retry repeats it: by its link, with its
 * nickname, and with the access of a room it creates. */
export interface AskedJoin {
	readonly destination: RoomDestination;
	readonly nick: JoinNicknameIntent;
}

/** A room to make under the access chosen for it, from the sidebar's field. */
export interface AskedRoom {
	readonly policy: RoomPolicy;
}

export interface JoinTarget {
	readonly directory: string;
	readonly room: string;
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

export interface ActionRefusal {
	readonly text: string;
	readonly failure: RoomsError;
	/** The join it answered, or none for a send. */
	readonly target?: JoinTarget;
	readonly until: number | null;
	/** Put away by the reader. It still holds the act to its wait, and says
	 * nothing once that has ended. */
	readonly dismissed?: true;
}

export function remaining(refusal: ActionRefusal | undefined, now = performance.now()): number {
	return refusal?.until == null ? 0 : Math.max(0, Math.ceil((refusal.until - now) / 1000));
}

/** The failure `refusal` keeps, naming the time its wait has left. */
export function failureNow(refusal: ActionRefusal): RoomsError {
	const { code, detail, advice } = refusal.failure;
	const left = remaining(refusal);
	return advice == null || left === 0
		? refusal.failure
		: new RoomsError(code, detail, { ...advice, retryAfterMs: left * 1000 });
}

export function admissionRefusal(error: unknown): RoomsError | null {
	const typed = roomsErrorIn(error);
	return typed != null && ["rate-limited", "admission-busy", "request-too-large"].includes(typed.code) ? typed : null;
}

export function rememberRefusal(
	projection: PageProjection,
	action: string,
	error: unknown,
	target?: ActionRefusal["target"],
): boolean {
	const typed = admissionRefusal(error);
	if (typed == null) return false;
	const before = projection.get().actionRefusals;
	// Repeated clicks cannot extend a cooldown that already belongs to this act.
	const standing = before.get(action);
	if (standing != null && remaining(standing) !== 0) {
		// One wait can cover every room of a directory. It is said for the room
		// asked for last, and again after it was dismissed, for the time it has left.
		// A refusal that names no room takes it from none.
		const moved = target != null && target.room !== "" &&
			(standing.target?.directory !== target.directory || standing.target.room !== target.room);
		if (standing.dismissed || moved) {
			const next = without(before, action);
			const said = moved ? target : standing.target;
			projection.set({ actionRefusals: next.set(action, { ...standing, target: said, dismissed: undefined }) });
		}
		return true;
	}
	const delay = typed.retryAfterMs;
	const next = new Map(before);
	if (!next.has(action) && next.size >= MAX_ACTION_REFUSALS) next.delete(next.keys().next().value!);
	next.set(action, {
		text: delay == null ? refusalText(error) : refusalBesideCountdown(error),
		failure: typed,
		target,
		until: delay == null ? null : performance.now() + delay,
	});
	projection.set({ actionRefusals: next });
	return true;
}

function without<V>(entries: ReadonlyMap<string, V>, key: string): Map<string, V> {
	const next = new Map(entries);
	next.delete(key);
	return next;
}

export function clearRefusal(projection: PageProjection, action: string): void {
	if (!projection.get().actionRefusals.has(action)) return;
	projection.set({ actionRefusals: without(projection.get().actionRefusals, action) });
}

/** Put a refusal away. One still cooling down keeps its time, so another try
 * is held to it. */
export function dismissRefusal(projection: PageProjection, action: string): void {
	const standing = projection.get().actionRefusals.get(action);
	if (standing == null) return;
	if (remaining(standing) === 0) return clearRefusal(projection, action);
	projection.set({
		actionRefusals: new Map(projection.get().actionRefusals).set(action, { ...standing, dismissed: true }),
	});
}

export function joinRefusalKeys(directory: string, room: string): readonly string[] {
	return ["join:" + directory, "join:" + JSON.stringify([directory, room.toLowerCase()])];
}

/** What tells one refused join from another. */
export function refusedJoinKey(directory: string, room: string): string {
	return joinRefusalKeys(directory, room)[1];
}

/** File a refused join as the latest. */
function fileRefusedJoin(projection: PageProjection, join: RefusedJoin): void {
	const key = refusedJoinKey(join.directory, join.room);
	const next = without(projection.get().refusedJoins, key);
	if (next.size >= MAX_ACTION_REFUSALS) next.delete(next.keys().next().value!);
	projection.set({ refusedJoins: next.set(key, join) });
}

/** Keep a join that failed for another reason than its directory's admission,
 * so it can be asked for again. */
export function keepRefusedJoin(
	projection: PageProjection,
	{ directory, room, asked, text }: Omit<RefusedJoin, "heldNick">,
): void {
	fileRefusedJoin(projection, { directory, room, asked, text, heldNick: nickHeld(projection, directory) });
}

/** The nickname a directory holds for this page now, or "" for none. */
export function nickHeld(projection: PageProjection, directory: string): string {
	return projection.get().dirs.get(dirId(directory))?.nick ?? "";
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
export function refusedAgain(projection: PageProjection, join: Omit<RefusedJoin, "heldNick">): void {
	if (standingRefusedJoin(projection.get(), join.directory, join.room) != null) keepRefusedJoin(projection, join);
}

/** A join landed, so nothing said of that room stands. A wait the whole
 * directory shares stands until it runs out. */
export function joinLanded(projection: PageProjection, directory: string, room: string): void {
	dropRefusedJoin(projection, directory, room);
	clearRefusal(projection, refusedJoinKey(directory, room));
	waitOver(projection, directory);
}

/** Forget a refused join the reader is done with. */
export function dropRefusedJoin(projection: PageProjection, directory: string, room: string): void {
	const key = refusedJoinKey(directory, room);
	if (!projection.get().refusedJoins.has(key)) return;
	projection.set({ refusedJoins: without(projection.get().refusedJoins, key) });
}

/** Forget every refused join on a directory the reader left. */
export function dropRefusedJoins(projection: PageProjection, directory: string): void {
	const before = projection.get().refusedJoins;
	const kept = [...before].filter(([, join]) => join.directory !== directory);
	if (kept.length !== before.size) projection.set({ refusedJoins: new Map(kept) });
}

/** A directory answered, so a wait it asked for that has run out says nothing
 * more. One still running stands. */
export function waitOver(projection: PageProjection, directory: string): void {
	const [key] = joinRefusalKeys(directory, "");
	if (remaining(projection.get().actionRefusals.get(key)) === 0) clearRefusal(projection, key);
}

/** The reader puts a refused join away. A wait it met still stands. */
export function dismissRefusedJoin(projection: PageProjection, { directory, room }: JoinTarget): void {
	dropRefusedJoin(projection, directory, room);
	for (const key of joinRefusalKeys(directory, room)) dismissRefusal(projection, key);
}

/** Remember the wait a join met, and with `asked` the join itself, so it can
 * be asked for again. A background report has no join to remember. */
export function rememberJoinRefusal(
	projection: PageProjection,
	directory: string,
	room: string,
	error: unknown,
	asked?: RefusedJoin["asked"],
): boolean {
	const typed = roomsErrorIn(error);
	const keys = joinRefusalKeys(directory, room);
	const key = typed?.retryScope === "room-join" ? keys[1] : keys[0];
	if (!rememberRefusal(projection, key, error, { directory, room })) return false;
	if (asked !== undefined && room !== "") {
		const { text } = projection.get().actionRefusals.get(key)!;
		keepRefusedJoin(projection, { directory, room, asked, text });
	}
	return true;
}

/** The wait that still holds a join to `room`, now said there and kept with
 * `asked` to try again. Undefined when nothing holds it. */
export function joinHeld(
	projection: PageProjection,
	directory: string,
	room: string,
	asked?: RefusedJoin["asked"],
): ActionRefusal | undefined {
	const wait = activeRefusal(projection.get().actionRefusals, joinRefusalKeys(directory, room));
	if (wait == null || remaining(wait) === 0) return undefined;
	rememberJoinRefusal(projection, directory, room, wait.failure, asked);
	return wait;
}

export function activeRefusal(
	refusals: ReadonlyMap<string, ActionRefusal>,
	actions: string | readonly string[],
): ActionRefusal | undefined {
	const now = performance.now();
	const keys = typeof actions === "string" ? [actions] : actions;
	let result: ActionRefusal | undefined;
	for (const key of keys) {
		const candidate = refusals.get(key);
		if (candidate != null && (result == null || remaining(candidate, now) > remaining(result, now))) {
			result = candidate;
		}
	}
	return result;
}
