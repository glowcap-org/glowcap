// Refusal stays beside the action that caused it. A cooldown schedules no work:
// expiry only enables another explicit gesture. Each page owns its bounded map.
import { RoomsError, roomsErrorIn } from "../../lib/error_codes.ts";
import { refusalBesideCountdown, refusalText } from "../../lib/text/failure.ts";
import type { PageProjection } from "./store/projection.ts";
import type { RoomDestination } from "./joining.ts";
import type { JoinNicknameIntent } from "./controller/session.ts";

/** Refusals one page keeps, oldest dropped first. */
const MAX_ACTION_REFUSALS = 512;

/** A join as it was asked for, so a retry repeats it: by its link, with its
 * nickname, and with the access of a room it creates. */
export interface AskedJoin {
	readonly destination: RoomDestination;
	readonly nick: JoinNicknameIntent;
}

export interface JoinTarget {
	readonly directory: string;
	readonly room: string;
	/** The join that asked, or null for a room picked by its name alone. A
	 * report that does not know leaves it out, and what was known stands. */
	readonly asked?: AskedJoin | null;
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
		const moved = target != null &&
			(standing.target?.directory !== target.directory || standing.target.room !== target.room ||
				(target.asked !== undefined && target.asked !== standing.target.asked));
		if (standing.dismissed || moved) {
			const next = new Map(before);
			next.delete(action);
			const said = { ...standing, target: moved ? target : standing.target, dismissed: undefined };
			projection.set({ actionRefusals: next.set(action, said) });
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

export function clearRefusal(projection: PageProjection, action: string): void {
	if (!projection.get().actionRefusals.has(action)) return;
	const next = new Map(projection.get().actionRefusals);
	next.delete(action);
	projection.set({ actionRefusals: next });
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
/** A join that starts over or lands leaves none of its refusals standing. */
export function clearJoinRefusals(projection: PageProjection, directory: string, room: string): void {
	for (const key of joinRefusalKeys(directory, room)) clearRefusal(projection, key);
}
export function rememberJoinRefusal(
	projection: PageProjection,
	directory: string,
	room: string,
	error: unknown,
	asked?: JoinTarget["asked"],
): boolean {
	const typed = roomsErrorIn(error);
	const keys = joinRefusalKeys(directory, room);
	return rememberRefusal(projection, typed?.retryScope === "room-join" ? keys[1] : keys[0], error, {
		directory,
		room,
		asked,
	});
}
export function activeRefusal(
	refusals: ReadonlyMap<string, ActionRefusal>,
	actions: string | readonly string[],
	now = performance.now(),
): ActionRefusal | undefined {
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
