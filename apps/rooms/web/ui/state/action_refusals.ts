// Refusal stays beside the action that caused it. A cooldown schedules no work:
// expiry only enables another explicit gesture. Each page owns its bounded map.
import { RoomsError, roomsErrorIn } from "../../../lib/error_codes.ts";
import { refusalBesideCountdown, refusalText } from "../../../lib/text/failure.ts";
import type { RoomsStore } from "./store.ts";

/** Refusals one page keeps, oldest dropped first. */
export const MAX_ACTION_REFUSALS = 512;

/** The room a refused join asked for. */
export interface JoinTarget {
	readonly directory: string;
	readonly room: string;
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
	store: RoomsStore,
	action: string,
	error: unknown,
	target?: ActionRefusal["target"],
): boolean {
	const typed = admissionRefusal(error);
	if (typed == null) return false;
	const before = store.get().actionRefusals;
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
			store.set({ actionRefusals: next.set(action, { ...standing, target: said, dismissed: undefined }) });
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
	store.set({ actionRefusals: next });
	return true;
}

/** `entries` without `key`, for a map the store holds. */
export function without<V>(entries: ReadonlyMap<string, V>, key: string): Map<string, V> {
	const next = new Map(entries);
	next.delete(key);
	return next;
}

export function clearRefusal(store: RoomsStore, action: string): void {
	if (!store.get().actionRefusals.has(action)) return;
	store.set({ actionRefusals: without(store.get().actionRefusals, action) });
}

/** Put a refusal away. One still cooling down keeps its time, so another try
 * is held to it. */
export function dismissRefusal(store: RoomsStore, action: string): void {
	const standing = store.get().actionRefusals.get(action);
	if (standing == null) return;
	if (remaining(standing) === 0) return clearRefusal(store, action);
	store.set({
		actionRefusals: new Map(store.get().actionRefusals).set(action, { ...standing, dismissed: true }),
	});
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
