// Room access controls render Rust policy values. Their cycle is a UI choice.
import { invariant } from "../../../../lib/invariant.ts";
import { applicationModule } from "../../rust/application.ts";
import type { RoomConv } from "../chat/conversation.ts";
import { isRoomPolicy, type RoomPolicy, type RoomPreset, roomPreset } from "../../../../lib/room/policy.ts";
export type { RoomPolicy, RoomPreset } from "../../../../lib/room/policy.ts";
export { nextRoomPreset, roomIsListed, roomPreset, standingOffered } from "../../../../lib/room/policy.ts";

const policies = new Map<RoomPreset, RoomPolicy>();
export function policyForRoomPreset(preset: RoomPreset): RoomPolicy {
	let policy = policies.get(preset);
	if (policy === undefined) {
		const raw: unknown = JSON.parse(applicationModule().roomPolicyForPreset(preset));
		invariant(isRoomPolicy(raw), "the Rooms application answered an invalid room policy");
		policies.set(preset, policy = Object.freeze(raw));
	}
	return policy;
}
export const openRoomPolicy = (): RoomPolicy => policyForRoomPreset("open");
export const privateRoomPolicy = (): RoomPolicy => policyForRoomPreset("private");

/** The policy an occupancy answer implies: an unlisted room is always
 * private. A listed room keeps an already-listed policy and opens otherwise. */
export function occupancyPolicy(policy: RoomPolicy, listed: boolean): RoomPolicy {
	if (!listed) return privateRoomPolicy();
	return policy.visibility === "listed" ? policy : openRoomPolicy();
}

/** Whether a member can go on watching `room` without taking part. Only a room
 * whose name anybody may enter can be watched, as on the join card. */
export function canWatchInstead(room: RoomConv): boolean {
	return room.membership.state === "joined" && !room.membership.seat?.watching && room.policyHeard &&
		roomPreset(room.policy) !== "private";
}
