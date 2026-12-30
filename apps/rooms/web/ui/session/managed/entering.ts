// Entering a room as its directory admits it, by name, by making it, or by a
// link. Every way keeps the wait a directory asked for, files the join that
// met it, and settles what was said of that join once it lands.
import { type DirId, dirId } from "../../directory.ts";
import { joinCreateRoom, joinJoinRoom, nameToCreate, nameToJoin } from "../../../../lib/text/join.ts";
import { roomCalled } from "../../text.ts";
import { openingNamed } from "./naming.ts";
import { roomRefused } from "../../../../lib/text/admission.ts";
import { alreadyInRoom } from "../../../../lib/text/attached.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { nicknameChoice } from "../../join_nick.ts";
import { askedRoom, roomLinkDestination } from "../../joining.ts";
import {
	type AskedJoin,
	clearRefusal,
	dropRefusedJoin,
	failureNow,
	joinHeld,
	joinLanded,
	joinRefusalKeys,
	refusedAgain,
	type RefusedJoin,
	rememberJoinRefusal,
} from "../../admission_feedback.ts";
import { policyForRoomPreset, type RoomPolicy } from "../../room_policy.ts";
import { convByPersistId, deliver, roomPublication, sysItem } from "../../store.ts";
import { toast } from "../../store/chrome.ts";
import type { PageProjection } from "../../store/projection.ts";
import { openJoined } from "./going_in.ts";
import { enterNamedRoom, openNewRoom, retryCannotHelp, savedRoom } from "./named_room.ts";
import type { ConversationOpening } from "./openings.ts";
import type { ManagedRoomsSession } from "./session.ts";

/** Say in conversation `id` that the room just asked for is the one it is in. */
export function sayAlreadyIn(projection: PageProjection, id: string): void {
	const key = convByPersistId(projection, id)?.key;
	if (key != null) deliver(projection, key, sysItem(projection, alreadyInRoom));
}

export function roomEntries(projection: PageProjection, session: ManagedRoomsSession) {
	/** Open the room `name`, to watch it unless `asked` joins it. */
	async function pick(
		id: DirId,
		name: string,
		asked: AskedJoin | null = null,
		keepsPage?: () => boolean,
	): Promise<void> {
		await session.openings.run(
			(opening) => namedRoom(id, name, policyForRoomPreset("open"), opening, asked),
			{ kind: "room", directory: id, name },
			undefined,
			keepsPage,
		);
	}
	function make(id: DirId, name: string, policy: RoomPolicy): Promise<void> {
		return session.openings.run(
			(opening) =>
				admitted(
					id,
					name,
					opening,
					{ policy },
					async () => {
						const asks = { lead: nameToCreate(name), act: joinCreateRoom };
						await openingNamed(projection, session, id, asks, opening);
						await openNewRoom(session, id, name, policy, opening).catch(givenUp(id, name, policy, opening));
					},
				),
			{ kind: "room", directory: id, name },
		);
	}
	/** Whoever gave up on a private room has stopped listening for how its
	 * making ends. One that may exist is said in a notice and not offered again. */
	const givenUp = (id: DirId, name: string, policy: RoomPolicy, opening: ConversationOpening) => (error: unknown) => {
		if (opening.signal.aborted && retryCannotHelp(policy.visibility === "secret", error)) {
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
		// A room picked by its name alone is opened to watch, and made when
		// nobody has.
		const watchOnly = asked != null && "destination" in asked && asked.nick.kind === "none";
		const watch = asked == null || watchOnly;
		const standing = async (held: string, elsewhere: boolean) => {
			let already = true;
			if (watch) await opening.select(held);
			else already = await openJoined(projection, session, held, opening);
			if (elsewhere && already) sayAlreadyIn(projection, held);
		};
		// A room this session holds its own entrance to asks its directory
		// nothing, so no wait holds it.
		const saved = savedRoom(session, id, name);
		if (saved != null) {
			await standing(saved, false);
			return joinLanded(projection, id, name);
		}
		await admitted(
			id,
			name,
			opening,
			asked,
			async () => {
				const asks = { lead: nameToJoin(roomCalled(name, false)), act: joinJoinRoom };
				await enterNamedRoom(session, id, name, policy, opening, {
					watch,
					named: watchOnly ? null : () => openingNamed(projection, session, id, asks, opening),
					peered: (row) => {
						if (row.kind !== "room" || row.publication == null) return false;
						const listed = roomPublication(
							projection.get().dirs.get(dirId(row.directory)),
							row.publication,
						);
						return listed == null || listed.kind === "foreign";
					},
					standing,
				}).catch(givenUp(id, name, policy, opening));
			},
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
		const wait = joinHeld(projection, id, name, asked);
		if (wait != null) throw failureNow(wait);
		for (const key of joinRefusalKeys(id, name)) clearRefusal(projection, key);
		try {
			await enter();
			joinLanded(projection, id, name);
		} catch (error) {
			const left = opening.signal.aborted;
			if (!rememberJoinRefusal(projection, id, name, error, left ? undefined : asked) && !left) {
				refusedAgain(projection, { directory: id, room: name, asked, text: refusalText(error) });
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
