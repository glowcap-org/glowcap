// Supervisor reports are snapshots. Only a new failure is a journal event.
import * as store from "../../store.ts";
import type { PageProjection } from "../../store/projection.ts";
import { dirId } from "../../directory.ts";
import { managedSessionText as text } from "../../../../lib/text/managed_session.ts";
import {
	type ActionRefusal,
	admissionRefusal,
	clearRefusal,
	joinRefusalKeys,
	rememberJoinRefusal,
} from "../../admission_feedback.ts";
import { projectedError, roomsErrorIn } from "../../../../lib/error_codes.ts";
import {
	DIRECT_UNCERTAIN,
	INVITATION_ENDED,
	JOIN_UNCERTAIN,
	REGISTRATION_UNCERTAIN,
} from "../../../../lib/failure_data.ts";
import { failureSaid, refusalText } from "../../../../lib/text/failure.ts";
import { leaveLine } from "../../left_place.ts";
import type { RoomMembershipWait } from "../../conversation.ts";
import type { DirId } from "../../directory.ts";
import type { LeaveFailure } from "../../store/projection.ts";
import type { MembershipAnswers, MembershipState } from "./membership_answers.ts";
import type { MembershipFailure as Failure } from "./model.ts";

function destination(projection: PageProjection, target: Failure["target"]): ActionRefusal["target"] | null {
	if (target.kind === "directory") return { directory: target.id, room: "" };
	if (target.kind !== "room") return null;
	const room = store.convByPersistId(projection, target.id);
	return room?.type === "room" ? { directory: room.dir, room: room.id } : null;
}

function sameSet(held: ReadonlySet<string>, next: ReadonlySet<string>): boolean {
	return held.size === next.size && [...next].every((id) => held.has(id));
}
/** A leave's place as its report names it, because its row no longer holds
 * that membership. */
function leaveOf(failure: Failure): Omit<LeaveFailure, "why"> | null {
	const { target } = failure;
	const { of, directory, name, retired } = target;
	if (target.kind !== "leave" || of == null || directory == null || retired == null) return null;
	return { of, directory, name: name ?? "", retired, final: failure.final === true };
}
function sameLeaves(held: ReadonlyMap<string, LeaveFailure>, next: ReadonlyMap<string, LeaveFailure>): boolean {
	return held.size === next.size && [...next].every(([id, leave]) => {
		const was = held.get(id);
		return was?.of === leave.of && was.directory === leave.directory && was.name === leave.name &&
			was.retired === leave.retired && was.final === leave.final && was.why === leave.why;
	});
}

/** One prior failure map borrows the last report's bounded scalar strings.
 * Membership limits bound its entries. Each next report replaces it. Retaining
 * this projection prevents unrelated workspace wakes from filling the journal
 * with unchanged failures. Clearing a failure allows a later recurrence. */
export function membershipStatus(
	projection: PageProjection,
	report: (source: string, error: unknown) => void,
	answers: MembershipAnswers,
): (state: MembershipState) => void {
	let previous = new Map<string, string>();
	let feedback = new Map<string, ActionRefusal>();
	let sourceFailure: string | undefined;
	// Rooms whose join waits for the person, with the failure each waits on.
	let waiting = new Map<string, RoomMembershipWait>();
	let unopened = new Set<string>();
	let unregistered = new Set<DirId>();
	// The answers say which rows and leaves wait on an act, from each report
	// and each ask alike, so busy has that one source on every page. This
	// listener lasts as long as the answers do, which is the session's life.
	answers.subscribe(() => {
		const held = projection.get();
		const busy = answers.busyRows();
		if (!sameSet(held.membershipBusy, busy)) projection.set({ membershipBusy: busy });
		const leaving = answers.busyLeaves();
		if (!sameSet(held.leaveBusy, leaving)) projection.set({ leaveBusy: leaving });
	});
	return (state) => {
		const current = new Map<string, string>();
		const nextFeedback = new Map<string, ActionRefusal>();
		const nextWaiting = new Map<string, RoomMembershipWait>();
		const nextUnopened = new Set<string>();
		const nextUnregistered = new Set<DirId>();
		const leaves = new Map<string, LeaveFailure>();
		for (const failure of state.failures ?? []) {
			const key = `${failure.target.kind}:${failure.target.id}`;
			current.set(key, failure.reason);
			const error = projectedError(failure.failure, failure.reason);
			const left = leaveOf(failure);
			if (left != null) leaves.set(failure.target.id, { ...left, why: refusalText(error) });
			if (previous.get(key) !== failure.reason) {
				report(left == null ? text.roomsConnection : leaveLine(left, projection.get()), error);
			}
			// A leave's refusal is told in its own notice (`LeaveFailureNotice`),
			// never as a join's.
			const refusal = failure.target.kind === "leave" ? null : admissionRefusal(error);
			if (refusal != null) {
				const target = destination(projection, failure.target);
				if (target != null) {
					const keys = joinRefusalKeys(target.directory, target.room);
					const action = keys[refusal.retryScope === "room-join" ? 1 : 0];
					if (previous.get(key) === failure.reason) {
						// An unchanged snapshot cannot renew advice or claim a newer
						// gesture's feedback. Retain only this report's exact object.
						const owned = feedback.get(action);
						if (owned != null) nextFeedback.set(action, owned);
					} else {
						const before = projection.get().actionRefusals.get(action);
						rememberJoinRefusal(projection, target.directory, target.room, refusal);
						const after = projection.get().actionRefusals.get(action)!;
						const shared = feedback.get(action) === after || nextFeedback.get(action) === after;
						if (before !== after || shared) nextFeedback.set(action, after);
					}
				}
			}
			const code = roomsErrorIn(error)?.code;
			if (failure.target.kind === "room" && (code === JOIN_UNCERTAIN || code === INVITATION_ENDED)) {
				// A join whose outcome is unknown, or whose invitation was spent,
				// waits for the person, so the room says so instead of showing a
				// join under way.
				const room = store.convByPersistId(projection, failure.target.id);
				if (room?.type === "room") {
					nextWaiting.set(room.key, code);
					store.setRoomWaiting(projection, room.key, code);
				}
			}
			if (failure.target.kind === "direct" && roomsErrorIn(error)?.code === DIRECT_UNCERTAIN) {
				// An opening whose outcome is unknown waits for the reader, so the
				// line offers its Reconnect.
				const line = store.convByPersistId(projection, failure.target.id);
				if (line?.type === "dm") {
					nextUnopened.add(line.key);
					if (line.openingUncertain !== true) store.put(projection, { ...line, openingUncertain: true });
				}
			}
			if (failure.target.kind === "directory") {
				const id = dirId(failure.target.id);
				if (projection.get().dirs.has(id)) {
					// An unknown registration outcome is marked, so a viewer who
					// cannot press Retry connection is told who can.
					const uncertain = refusal == null && code === REGISTRATION_UNCERTAIN;
					if (uncertain) nextUnregistered.add(id);
					store.patchDir(projection, id, {
						session: "disconnected",
						statusText: refusal != null
							? refusalText(refusal)
							: uncertain
							? failureSaid(REGISTRATION_UNCERTAIN)
							: text.directoryUnavailable,
						registrationUncertain: uncertain ? true : undefined,
					});
				}
			}
		}
		previous = current;
		// Each page reads the session's report, so a reload and every attached
		// page show what the session holds: a failed leave, and through the
		// answers, an act under way.
		const held = projection.get();
		if (state.sourceFailure == null && !sameLeaves(held.leaveFailures, leaves)) {
			projection.set({ leaveFailures: leaves });
		}
		for (const [key, wait] of waiting) {
			const room = store.getConv(projection, key);
			const shown = room?.type === "room" && room.membership === "unavailable" && room.membershipWait === wait;
			if (nextWaiting.get(key) !== wait && shown) store.setRoomMembership(projection, key, "joining");
		}
		waiting = nextWaiting;
		for (const id of unregistered) {
			if (!nextUnregistered.has(id) && projection.get().dirs.get(id)?.registrationUncertain === true) {
				store.patchDir(projection, id, { registrationUncertain: undefined });
			}
		}
		unregistered = nextUnregistered;
		for (const key of unopened) {
			const line = store.getConv(projection, key);
			if (!nextUnopened.has(key) && line?.type === "dm" && line.openingUncertain === true) {
				// A press under way stays busy until the report that answers it.
				store.put(projection, { ...line, openingUncertain: undefined });
			}
		}
		unopened = nextUnopened;
		for (const [action, owned] of feedback) {
			if (!nextFeedback.has(action) && projection.get().actionRefusals.get(action) === owned) {
				clearRefusal(projection, action);
			}
		}
		feedback = nextFeedback;
		if (state.sourceFailure != null && state.sourceFailure !== sourceFailure) {
			report(text.workspaceAccess, state.sourceFailure);
		}
		sourceFailure = state.sourceFailure;
		// The page shows the report before a press it answers settles.
		answers.reported(state);
	};
}
