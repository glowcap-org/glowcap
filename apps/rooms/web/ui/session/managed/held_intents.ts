// What the changes this page still holds mean for what it shows: the standing
// the reader just chose, and the conversations they are leaving.
import { gestureScope } from "./gestures.ts";

export interface HeldIntent {
	name: string;
	args: string[];
	scope: string | null;
}
/** Every held change by its request, with what it asked for once known. */
type Held = ReadonlyMap<string, { readonly intent?: HeldIntent }>;

const STANDINGS = ["setStanding", "setDirectoryStanding", "setRoomStanding", "setEffectiveStanding"];

/** Changes whenever a held standing begins or ends. */
export function standingVersion(held: Held): string {
	return [...held].filter(([, { intent }]) => STANDINGS.includes(intent?.name ?? "")).map(([id]) => id).join(",");
}
export function heldStanding(
	held: Held,
	name: string,
	target: string | null,
	accepted: string | null,
): string | null {
	for (const { intent } of held.values()) {
		if (
			intent?.name === "setEffectiveStanding" &&
			intent.scope === gestureScope(name, target == null ? [] : [target])
		) {
			return intent.args[1] ?? null;
		}
		if (intent?.name === name && (target == null || intent.args[0] === target)) {
			return intent.args[target == null ? 0 : 1] ?? null;
		}
	}
	return accepted;
}
export function roomStandingPending(held: Held, target: string): boolean {
	const scope = gestureScope("setRoomStanding", [target]);
	return [...held.values()].some(({ intent }) =>
		intent?.scope === scope && (intent.name === "setRoomStanding" || intent.name === "setEffectiveStanding")
	);
}
/** Whether this page is leaving `conversation`, or the directory it is on. */
export function leaving(held: Held, conversation: string, directory: string): boolean {
	return [...held.values()].some(({ intent }) =>
		(intent?.name === "leaveConversation" && intent.args[0] === conversation) ||
		(intent?.name === "leaveDirectory" && intent.args[0] === directory)
	);
}
