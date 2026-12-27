// Two-stage managed-room creation and its capability-occurrence ownership.

import { Ref, retainCleanupFailures } from "@glowcap/runtime";
import { refuseCapabilityArguments } from "./argument_custody.ts";
import { ask, askWithCapabilities, type RequestSession } from "./ask.ts";
import { parseRoomsSturdyref } from "./locator.ts";
import { isManagedRoomId, newManagedRoomId } from "./limits.ts";
import { OPEN_MANAGED, ROOM_AUTHORITIES } from "./protocol.ts";
import { OPEN_ROOM_POLICY, type RoomPolicy } from "./room/policy.ts";

interface ManagedRoomAnswer {
	room: Ref;
	roomLink: string;
	managerLink: string;
}

export async function openManagedRoom(
	session: RequestSession,
	directory: Ref,
	name: string,
	options: { policy?: RoomPolicy; roomId?: string } = {},
): Promise<ManagedRoomAnswer> {
	const policy = options.policy ?? OPEN_ROOM_POLICY;
	const roomId = options.roomId ?? newManagedRoomId();
	if (!isManagedRoomId(roomId)) {
		throw new Error("a managed room id is invalid");
	}
	const answer = await askWithCapabilities(
		session,
		directory,
		OPEN_MANAGED,
		[name, policy.visibility, policy.entry, policy.speaking, roomId],
		`the directory did not answer opening managed room "${name}"`,
	);
	if (!Array.isArray(answer) || answer.length !== 2 || !(answer[0] instanceof Ref) || !(answer[1] instanceof Ref)) {
		refuseCapabilityArguments(
			session,
			[answer],
			"the directory answered managed room creation without room and bootstrap capabilities",
		);
	}
	const room = answer[0];
	const bootstrap = answer[1];
	let roomLink: string;
	let managerLink: string;
	try {
		const authority = await ask(
			session,
			bootstrap,
			ROOM_AUTHORITIES,
			[],
			"the room manager bootstrap did not answer its authorities",
		);
		if (
			!Array.isArray(authority) || authority.length !== 2 || typeof authority[0] !== "string" ||
			authority[0] === "" || typeof authority[1] !== "string" || authority[1] === ""
		) {
			throw new Error("the room manager bootstrap answered incomplete authority");
		}
		[roomLink, managerLink] = authority;
		if (
			parseRoomsSturdyref(roomLink).swissnum.length === 0 ||
			parseRoomsSturdyref(managerLink).swissnum.length === 0
		) throw new Error("the room manager bootstrap answered empty authority");
	} catch (error) {
		await retainCleanupFailures(error, [() => session.release(bootstrap), () => session.release(room)]);
		throw error;
	}
	try {
		session.release(bootstrap);
	} catch (error) {
		// A release can fail after consuming its occurrence. Never attempt it a
		// second time, and retire only the room that cannot be returned safely.
		await retainCleanupFailures(error, [() => session.release(room)]);
		throw error;
	}
	return { room, roomLink, managerLink };
}
