// Entering a room as its directory admits it, by name, by making it, or by a
// link. Every way keeps the wait a directory asked for, files the join that
// met it, and settles what was said of that join once it lands.
import { type DirId } from "../../directory.ts";
import { roomRefused } from "../../../../lib/text/admission.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { nicknameChoice } from "../../join_nick.ts";
import { askedRoom, roomLinkDestination } from "../../joining.ts";
import {
	activeRefusal,
	type AskedJoin,
	clearRefusal,
	dropRefusedJoin,
	failureNow,
	joinLanded,
	joinRefusalKeys,
	type RefusedJoin,
	remaining,
	rememberJoinRefusal,
	retryRefused,
	standingRefusedJoin,
} from "../../admission_feedback.ts";
import { policyForRoomPreset, type RoomPolicy } from "../../room_policy.ts";
import { toast } from "../../store/chrome.ts";
import type { PageProjection } from "../../store/projection.ts";
import { enterNamedRoom, openNewRoom, roomMayBeMade, savedRoom } from "./named_room.ts";
import type { ConversationOpening } from "./openings.ts";
import type { ManagedRoomsSession } from "./session.ts";

export function roomEntries(projection: PageProjection, session: ManagedRoomsSession) {
	async function pick(id: DirId, name: string): Promise<void> {
		await session.openings.run((opening) => namedRoom(id, name, policyForRoomPreset("open"), opening, null), {
			kind: "room",
			directory: id,
			name,
		});
	}
	function make(id: DirId, name: string, policy: RoomPolicy): Promise<void> {
		return session.openings.run(
			(opening) =>
				admitted(
					id,
					name,
					opening,
					{ policy },
					() => openNewRoom(session, id, name, policy, opening).catch(givenUp(id, name, policy, opening)),
				),
			{ kind: "room", directory: id, name },
		);
	}
	/** Whoever gave up on a private room has stopped listening for how its
	 * making ends. One that may exist is said in a notice and not offered again. */
	const givenUp = (id: DirId, name: string, policy: RoomPolicy, opening: ConversationOpening) => (error: unknown) => {
		if (opening.signal.aborted && policy.visibility === "secret" && roomMayBeMade(error)) {
			dropRefusedJoin(projection, id, name);
			toast(projection, "failure", roomRefused(name, refusalText(error)));
		}
		throw error;
	};
	async function namedRoom(
		id: DirId,
		name: string,
		policy: RoomPolicy,
		opening: ConversationOpening,
		asked: RefusedJoin["asked"],
	): Promise<void> {
		// A room this session holds its own entrance to asks its directory
		// nothing, so no wait holds it.
		const saved = savedRoom(session, id, name);
		if (saved != null) {
			await opening.select(saved);
			return joinLanded(projection, id, name);
		}
		await admitted(
			id,
			name,
			opening,
			asked,
			() => enterNamedRoom(session, id, name, policy, opening).catch(givenUp(id, name, policy, opening)),
		);
	}
	/** Enter a room as its directory admits it: a wait it asked for is kept, and
	 * a refusal files the join that met it. One the reader gave up on leaves the
	 * wait and no join to retry. */
	async function admitted(
		id: DirId,
		name: string,
		opening: ConversationOpening,
		asked: RefusedJoin["asked"],
		enter: () => Promise<void>,
	): Promise<void> {
		const keys = joinRefusalKeys(id, name);
		const refusal = activeRefusal(projection.get().actionRefusals, keys);
		if (refusal != null && remaining(refusal) > 0) {
			rememberJoinRefusal(projection, id, name, refusal.failure, asked);
			throw failureNow(refusal);
		}
		for (const key of keys) clearRefusal(projection, key);
		try {
			await enter();
			joinLanded(projection, id, name);
		} catch (error) {
			const left = opening.signal.aborted;
			if (!rememberJoinRefusal(projection, id, name, error, left ? undefined : asked) && !left) {
				// One kept from before says why it was refused last.
				const kept = standingRefusedJoin(projection.get(), id, name);
				if (kept != null) retryRefused(projection, kept, refusalText(error));
			}
			throw error;
		}
	}
	/** Enter the room a link opens, as its directory admits it. Settles to the
	 * directory that holds it. */
	async function enterByLink(asked: AskedJoin, home: boolean, opening: ConversationOpening): Promise<DirId> {
		const { address, room: name } = asked.destination;
		const plan = roomLinkDestination(address, name);
		if (plan === null) throw new LocalRefusal("not-room-entry");
		await admitted(plan.directory, askedRoom(asked.destination), opening, asked, async () => {
			const room = await session.actions.roomLink(plan.directory, plan.link, plan.label, {
				route: plan.address,
				nick: nicknameChoice(projection.get().dirs.get(plan.directory), asked.nick),
				home,
			}, opening);
			if (room != null) await opening.select(room);
			opening.signal.throwIfAborted();
		});
		return plan.directory;
	}
	return { pick, make, namedRoom, enterByLink };
}
