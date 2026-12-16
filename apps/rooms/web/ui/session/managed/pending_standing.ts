// The standing a change still on its way sets, which the page shows before the
// session reports it, read from the intents of the changes the page holds.
import { gestureScope } from "./gestures.ts";

/** A held change's intent: its command, arguments, and conflict scope. */
export interface StandingIntent {
	readonly name: string;
	readonly args: readonly string[];
	readonly scope: string | null;
}

/** The intents of the changes the page holds, by operation id. */
export type HeldIntents = Iterable<readonly [id: string, intent: StandingIntent | undefined]>;

const STANDING_COMMANDS = ["setStanding", "setDirectoryStanding", "setRoomStanding", "setEffectiveStanding"];

/** Names the held changes that set a standing, so a change among them redraws it. */
export function standingVersion(held: HeldIntents): string {
	return [...held].filter(([, intent]) => STANDING_COMMANDS.includes(intent?.name ?? "")).map(([id]) => id)
		.join(",");
}

/** The standing `name` on `target` shows: the one a held change sets, or
 * `accepted`, the session's. */
export function pendingStanding(
	held: HeldIntents,
	name: string,
	target: string | null,
	accepted: string | null,
): string | null {
	for (const [, intent] of held) {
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

/** Whether a held change sets the standing of the room `target`. */
export function roomStandingPending(held: HeldIntents, target: string): boolean {
	const scope = gestureScope("setRoomStanding", [target]);
	return [...held].some(([, intent]) =>
		intent?.scope === scope &&
		(intent.name === "setRoomStanding" || intent.name === "setEffectiveStanding")
	);
}
