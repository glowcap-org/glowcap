// How the page names what a failed leave leaves. A room is named by itself,
// and by its directory too when another room the page shows, or another
// failed leave, has the same name in a different directory.
import {
	earlierMembershipHeld,
	leaveFailed,
	leaveFailedRooms,
	leaveKept,
	type LeftPlace,
} from "../../lib/text/conversation.ts";
import { dirId } from "./directory.ts";
import type { LeaveFailure, State } from "./store/projection.ts";
import { directoryName } from "./text.ts";

/** The line a failed leave is told with: a removed row's leave failed, a
 * changed row's earlier membership still stands, or the place refused the
 * leave for good, so what it would end may stay until a restart ends the
 * connection it was made over. */
export function leaveLine(
	leave: Omit<LeaveFailure, "why">,
	state: Pick<State, "convs" | "leaveFailures" | "homeDirectory">,
): string {
	const place = leftPlace(leave, state);
	if (leave.final) return leaveKept(place);
	return leave.retired === "changed" ? earlierMembershipHeld(place) : leaveFailed(place);
}

export function leftPlace(
	leave: Omit<LeaveFailure, "why">,
	state: Pick<State, "convs" | "leaveFailures" | "homeDirectory">,
): LeftPlace {
	const directory = directoryName(dirId(leave.directory), state.homeDirectory);
	switch (leave.of) {
		case "directory":
			return { of: "directory", directory };
		case "direct":
			return { of: "direct", name: leave.name };
		case "room": {
			const name = leave.name.toLowerCase();
			const elsewhere = (dir: string, room: string) => dir !== leave.directory && room.toLowerCase() === name;
			const collides =
				[...state.convs.values()].some((conv) => conv.type === "room" && elsewhere(conv.dir, conv.id)) ||
				[...state.leaveFailures.values()].some((other) =>
					other.of === "room" && elsewhere(other.directory, other.name)
				);
			return { of: "room", name: leave.name, on: collides ? directory : null };
		}
	}
}

/** One line of failed leaves: a single leave, or the removed rooms of one
 * directory whose leaves the session still tries, when there are several.
 * `ids` are the leaves' own ids, first to last as the session reported them. */
export interface LeaveLine {
	readonly ids: readonly string[];
	readonly leave: LeaveFailure;
	/** The rooms a line of several names, or null for a single leave. */
	readonly rooms: readonly string[] | null;
}

/** The lines `leaves` are told in. Removing several rooms of one directory
 * at once is one act, so their leaves the session still tries share one line
 * and one retry. Every other leave keeps its own line: a changed row's, one
 * refused for good, which is dismissed on its own, and a directory's or a
 * direct conversation's. */
export function leaveLines(leaves: ReadonlyMap<string, LeaveFailure>): LeaveLine[] {
	const lines: { ids: string[]; leave: LeaveFailure; rooms: string[] }[] = [];
	const shared = new Map<string, { ids: string[]; leave: LeaveFailure; rooms: string[] }>();
	for (const [id, leave] of leaves) {
		const shares = leave.of === "room" && leave.retired === "removed" && !leave.final;
		const line = shares ? shared.get(leave.directory) : undefined;
		if (line != null) {
			line.ids.push(id);
			line.rooms.push(leave.name);
			continue;
		}
		const started = { ids: [id], leave, rooms: [leave.name] };
		lines.push(started);
		if (shares) shared.set(leave.directory, started);
	}
	return lines.map((line) => ({ ...line, rooms: line.ids.length > 1 ? line.rooms : null }));
}

/** What `line` says before why its leave failed. */
export function leaveLinesSaid(
	line: LeaveLine,
	state: Pick<State, "convs" | "leaveFailures" | "homeDirectory">,
): string {
	return line.rooms == null
		? leaveLine(line.leave, state)
		: leaveFailedRooms(directoryName(dirId(line.leave.directory), state.homeDirectory), line.rooms);
}
