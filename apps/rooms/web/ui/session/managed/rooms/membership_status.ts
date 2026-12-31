// Supervisor reports are snapshots. Only a new failure is a journal event.
import * as store from "../../../store.ts";
import type { PageProjection } from "../../../store/projection.ts";
import { joinStop, roomIssue } from "../../../rooms/conversation.ts";
import { dirId } from "../../../rooms/directory.ts";
import { managedSessionText as text } from "../../../../../lib/text/managed_session.ts";
import {
	type ActionRefusal,
	admissionRefusal,
	clearRefusal,
	joinRefusalKeys,
	remaining,
	rememberJoinRefusal,
} from "../../../rooms/admission_feedback.ts";
import { projectedError, roomsErrorIn } from "../../../../../lib/error_codes.ts";
import { DIRECT_UNCERTAIN } from "../../../../../lib/failure_data.ts";
import { refusedName } from "../../../rooms/refused_name.ts";
import { failureSaid, refusalText } from "../../../../../lib/text/failure.ts";

/** `stands` says no wait clears the failure: the session tries again only once
 * something it names changes, or when it is asked to. */
type Failure = { target: { kind: string; id: string }; reason: string; stands?: boolean; failure?: unknown };
type MembershipStatus = { failures?: readonly Failure[]; sourceFailure?: string };

/** Whether two refusals are one wait, which another room can be shown under. */
const same = (one: ActionRefusal | undefined, other: ActionRefusal | undefined) =>
	one != null && one.failure === other?.failure;

function destination(projection: PageProjection, target: Failure["target"]): ActionRefusal["target"] | null {
	if (target.kind === "directory") return { directory: target.id, room: "" };
	if (target.kind !== "room") return null;
	const room = store.convByPersistId(projection, target.id);
	return room?.type === "room" ? { directory: room.dir, room: room.id } : null;
}

/** One prior failure map borrows the last report's bounded scalar strings.
 * Membership limits bound its entries. Each next report replaces it. Retaining
 * this projection prevents unrelated workspace wakes from filling the journal
 * with unchanged failures. Clearing a failure allows a later recurrence. */
export function membershipStatus(
	projection: PageProjection,
	report: (source: string, error: unknown) => void,
	registration: (directory: string, error?: unknown) => void = () => {},
): (state: MembershipStatus) => void {
	let previous = new Map<string, string>();
	let feedback = new Map<string, ActionRefusal>();
	let sourceFailure: string | undefined;
	// Rooms whose join waits for the person.
	let stopped = new Set<string>();
	let unopened = new Set<string>();
	return (state) => {
		if (state.sourceFailure != null && state.sourceFailure !== sourceFailure) {
			report(text.workspaceAccess, state.sourceFailure);
		}
		sourceFailure = state.sourceFailure;
		// A failed workspace read tells us nothing about pending joins.
		// Keep their retry actions until a membership report supersedes them.
		if (sourceFailure != null && !state.failures?.length) return;
		const current = new Map<string, string>();
		const nextFeedback = new Map<string, ActionRefusal>();
		const nextStopped = new Set<string>();
		const nextUnopened = new Set<string>();
		for (const failure of state.failures ?? []) {
			const key = `${failure.target.kind}:${failure.target.id}`;
			current.set(key, failure.reason);
			const error = projectedError(failure.failure, failure.reason);
			if (previous.get(key) !== failure.reason) report(text.roomsConnection, error);
			const refusal = admissionRefusal(error);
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
						// A report never takes a wait that still stands from the room it
						// was last said for.
						if (remaining(before) === 0) {
							rememberJoinRefusal(projection, target.directory, target.room, refusal);
						}
						const after = projection.get().actionRefusals.get(action)!;
						const shared = same(feedback.get(action), after) || same(nextFeedback.get(action), after);
						if (before !== after || shared) nextFeedback.set(action, after);
					}
				}
			}
			const code = roomsErrorIn(error)?.code;
			if (failure.stands === true) {
				// A join that no wait can finish is over, so the room says why
				// instead of showing one under way. A directory that refused its
				// reader's name lets them into none of its rooms.
				const refusedBy = failure.target.kind === "directory" && refusedName(code) != null
					? dirId(failure.target.id)
					: null;
				for (const room of projection.get().convs.values()) {
					if (room.type !== "room") continue;
					const over = refusedBy == null
						? failure.target.kind === "room" && room.persistId === failure.target.id
						: room.dir === refusedBy && (room.membership.state === "joining" || joinStop(room) != null);
					if (!over) continue;
					nextStopped.add(room.key);
					// The room's own reason for ending a membership says more than its code.
					const heard = code != null && joinStop(room) === code ? roomIssue(room) : "";
					const said = heard || (code == null ? refusalText(error) : failureSaid(code));
					if (room.membership.state === "joined") {
						// The seat they watch from stands until the next one is granted.
						store.setWatcherRefused(projection, room.key, { issue: said, code: code ?? "" });
						continue;
					}
					store.setRoomMembership(projection, room.key, {
						state: "unavailable",
						issue: said,
						stopped: code ?? "",
					});
				}
			}
			if (failure.target.kind === "direct" && code === DIRECT_UNCERTAIN) {
				// An opening whose outcome is unknown waits for the reader, so the
				// line offers its Reconnect.
				const line = store.convByPersistId(projection, failure.target.id);
				if (line?.type === "dm") {
					nextUnopened.add(line.key);
					if (line.line.state !== "uncertain") {
						const saved = line.line.state === "live" ? "live" : "introducing";
						store.put(projection, { ...line, line: { state: "uncertain", saved } });
					}
				}
			}
			const id = dirId(failure.target.id);
			const registering = failure.target.kind === "directory";
			if (registering && !previous.has(key)) registration(id, error);
			// A directory asked for no nickname has only its listing to say
			// whether it answers.
			const listing = failure.target.kind === "discovery" &&
				projection.get().dirs.get(id)?.requestedNick === "";
			// A failure that clears by itself is said as the directory being out
			// of reach.
			const known = failure.stands === true ? code : null;
			if (listing || (registering && projection.get().dirs.has(id))) {
				store.patchDir(projection, id, {
					session: "disconnected",
					statusText: refusal != null
						? refusalText(refusal)
						: known != null
						? failureSaid(known)
						: text.directoryUnavailable,
				});
			}
		}
		for (const key of previous.keys()) {
			if (key.startsWith("directory:") && !current.has(key)) registration(key.slice("directory:".length));
		}
		previous = current;
		for (const key of stopped) {
			const room = store.getConv(projection, key);
			if (room?.type !== "room" || nextStopped.has(key)) continue;
			if (joinStop(room) != null) store.setRoomMembership(projection, key, { state: "joining" });
			else store.setWatcherRefused(projection, key, null);
		}
		stopped = nextStopped;
		for (const key of unopened) {
			const line = store.getConv(projection, key);
			if (!nextUnopened.has(key) && line?.type === "dm" && line.line.state === "uncertain") {
				store.put(projection, { ...line, line: { state: line.line.saved } });
			}
		}
		unopened = nextUnopened;
		for (const [action, owned] of feedback) {
			if (!nextFeedback.has(action) && same(projection.get().actionRefusals.get(action), owned)) {
				clearRefusal(projection, action);
			}
		}
		feedback = nextFeedback;
	};
}
