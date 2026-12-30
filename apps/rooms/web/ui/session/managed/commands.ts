// Slash commands select exact conversation fields. Command names confer no
// authority and never cause recovery through a stronger entrance.
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { conversationById } from "./conversation_lookup.ts";
import { editLine } from "./edit.ts";
import type { Conv } from "../../conversation.ts";
import { canWatchInstead } from "../../room_policy.ts";
import { withdrawLine } from "./withdraw.ts";
import * as store from "../../store.ts";
import { type AskedJoin, joinLanded } from "../../admission_feedback.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { RoomsBrowserController } from "../../controller/browser.ts";
import type { RoomsRoomController } from "../../controller/session.ts";
import { sayAlreadyIn } from "./entering.ts";
import { takePart } from "./named_room.ts";
import { openingNamed } from "./naming.ts";
import { joinJoinRoom, nameToJoin } from "../../../../lib/text/join.ts";
import { managedSessionText } from "../../../../lib/text/managed_session.ts";
import type { ManagedRoomsSession } from "./session.ts";
import { type ConversationOpening, gaveUp } from "./openings.ts";
import { commandGrants, type CommandPowers } from "../../commands.ts";
import { type DirId, dirId, liveRoomCounts } from "../../directory.ts";
import { convCalled, directoryName, roomCalled } from "../../text.ts";
import { roomBearer } from "../bearer.ts";
import { linksNotShownHere, roomLinkHandedHint, roomLinkNoneHint } from "../../../../lib/text/room_link_answers.ts";
import { heldNickname } from "../../join_nick.ts";
import { dirAddress } from "../../page_bootstrap.ts";
import { askedRoom, roomLinkDestination } from "../../joining.ts";
import {
	cannotWatchHere,
	inviteWithoutTheRoom,
	kickWithoutModerator,
	leaveKeepsUnsent,
	linkNotHeldFor,
	linkRoomNotJoined,
	moderatorLinkLine,
	moderatorLinkTaken,
	noDirectoryToGiveBack,
	noLineToChange,
	noLineToTakeBack,
	noRoomToHandOver,
	noRoomToLink,
	noRoomToModerate,
	noRoomToSayThatIn,
	noSubjectOffered,
	notOnADirectory,
	notRegisteredForDirect,
	roomLinkLine,
	thatLinkDidNotOpen,
} from "../../../../lib/text/commands.ts";
import { roomsErrorIn } from "../../../../lib/error_codes.ts";

/** Run work that opens a direct line to `who`. The directory answers a name
 * nobody registered with its peer-offline code. That is the reader's typo,
 * said where they typed it. Anything else is the line itself failing and
 * stays one. */
async function unlessUnregistered(who: string, work: () => Promise<void>): Promise<string | null> {
	try {
		await work();
	} catch (error) {
		if (roomsErrorIn(error)?.code === "peer-offline") return notRegisteredForDirect(who);
		throw error;
	}
	return null;
}
/** What commands typed in `conv` act with. A command can wait behind a send
 * while the reader opens another conversation, so each acts on the one it was
 * typed in and never on the one on screen. */
export function managedCommandPowers(
	conv: Conv,
	page: RoomsPageContext,
	browser: Pick<RoomsBrowserController, "setTheme" | "showRoster" | "aboutConversation" | "aboutDirectory">,
	session: ManagedRoomsSession,
	rooms: RoomsRoomController,
	pick: (id: DirId, name: string, asked: AskedJoin, keepsPage?: () => boolean) => Promise<void>,
	select: (id: string) => Promise<void>,
	openDm: (peer: string, directory: DirId, keepsPage?: () => boolean) => Promise<string>,
	enterByLink: (asked: AskedJoin, home: boolean, opening: ConversationOpening) => Promise<DirId>,
	/** Whether the page stays where it is once a conversation this opens is
	 * ready, because the reader has typed on it since submitting the command. */
	keepsPage?: () => boolean,
): CommandPowers {
	const projection = page.projection;
	const active = () => store.getConv(projection, conv.key);
	const onScreen = () => projection.get().activeKey === conv.key;
	/** The reader is here with no card, Settings or Help open. One opened while a command waited
	 * may hold something typed, and the command would take its place. */
	const attending = () => {
		const { aboutConv, aboutDir, aboutMember, settingsOpen, helpOpen } = projection.get();
		return onScreen() && !aboutConv && aboutDir == null && aboutMember == null && !settingsOpen && !helpOpen;
	};
	const directory = () => active()?.dir;
	/** Whether leaving moves the page over something typed on it. */
	const pageDrops = () => onScreen() && page.unsavedForms.onPage;
	/** Leave, unless that `drops` something. The card asks about it
	 * while the reader is attending. Otherwise nothing is left, and the answer
	 * says so where the command was typed. */
	const leaving = async (drops: boolean, what: string, ask: () => void, leave: () => Promise<unknown>) => {
		if (!drops) await leave();
		else if (attending()) ask();
		else return leaveKeepsUnsent(what);
		return null;
	};
	const selected = () => {
		const row = active();
		return row == null || row.type === "directory" ? null : conversationById(session.current, row.persistId);
	};
	// A held room was entered by this exact link when its retained access was
	// imported from it or minted as it. Labels and room names prove nothing.
	const enteredBy = (link: string) => session.actions.roomEnteredBy(link);
	const edit = async (verb: "editLine" | "withdrawLine", text?: string) => {
		const row = selected();
		const line = row?.lines?.at(-1);
		if (row == null || line == null) return verb === "editLine" ? noLineToChange : noLineToTakeBack;
		const conversation = store.convByPersistId(projection, row.id);
		const item = conversation == null
			? null
			: store.historyOf(projection, conversation.key).find((item) =>
				item.kind === "chat" && item.lineId === line.id
			);
		if (verb === "withdrawLine" && conversation != null && item != null) {
			await withdrawLine(page, session, conversation.key, item.id);
		} else if (verb === "editLine" && conversation != null && item != null) {
			await editLine(page, session, conversation.key, item.id, text ?? "");
		} else await session.actions.run(verb, [row.id, String(line.id), ...(text == null ? [] : [text])]);
		return null;
	};
	// The listed room this session is in under `name` on the same directory as
	// `here`, or null. A name a reader types is matched the way the room list
	// shows it, and a private room's id is a label rather than a name.
	const roomNamed = (here: Extract<Conv, { type: "room" }>, name: string) => {
		const wanted = name.toLowerCase();
		return store.listedRoomsOn(projection.get().convs, here.dir).find((row) => row.id.toLowerCase() === wanted) ??
			null;
	};
	const powers: CommandPowers = {
		setRoomAudience: rooms.setRoomAudience,
		say: (text, key = conv.key) => store.deliver(projection, key, store.sysItem(projection, text)),
		joinRoom: async (name) => {
			const id = directory();
			if (id == null) return notOnADirectory;
			const dirs = projection.get().dirs;
			const held = dirs.get(id);
			const nick = held == null ? { kind: "exact", name: "" } as const : heldNickname(held);
			await pick(id, name, { destination: { address: dirAddress(dirs, id), room: name }, nick }, keepsPage);
			return null;
		},
		joinLink: async (link, name) => {
			try {
				const destination = roomLinkDestination(link, name);
				if (destination == null) throw new LocalRefusal("not-room-entry");
				const held = await enteredBy(link);
				if (held != null) {
					const row = conversationById(session.current, held);
					if (row?.kind === "room" && row.reconnect === "watching") {
						const id = dirId(row.directory);
						await session.openings.run(
							async (opening) => {
								const asks = { lead: nameToJoin(roomCalled(row.name, false)), act: joinJoinRoom };
								await openingNamed(projection, session, id, asks, opening);
								await takePart(session, held, "requested");
								await opening.select(held);
							},
							null,
							undefined,
							keepsPage,
						);
						joinLanded(projection, destination.directory, askedRoom({ address: link, room: name }));
						return null;
					}
					joinLanded(projection, destination.directory, askedRoom({ address: link, room: name }));
					if (keepsPage?.() !== true) await select(held);
					sayAlreadyIn(projection, held);
					return null;
				}
				const { directory: id, label } = destination;
				await session.openings.run(
					async (opening) => {
						const asks = { lead: nameToJoin(label || managedSessionText.sharedRoom), act: joinJoinRoom };
						await openingNamed(projection, session, id, asks, opening);
						// Read after the question, whose answer names the reader here.
						const rows = session.current?.intent.directories ?? [];
						const row = rows.find((row) => row.id === id);
						const nick = row?.nick || rows.find((row) => row.id === directory())?.nick || "";
						const asked: AskedJoin = {
							destination: { address: link, room: name },
							nick: nick === "" || row?.nickAllocation === "exact"
								? { kind: "exact", name: nick }
								: { kind: "automatic", base: nick },
						};
						await enterByLink(asked, row?.home ?? false, opening);
					},
					null,
					undefined,
					keepsPage,
				);
			} catch (error) {
				if (gaveUp(error)) throw error;
				return error instanceof LocalRefusal ? refusalText(error) : thatLinkDidNotOpen(refusalText(error));
			}
			return null;
		},
		leaveHere: async () => {
			const row = active();
			if (row == null) return null;
			if (row.type === "directory") {
				store.dismissDirectoryView(projection, row.key);
				return null;
			}
			return await leaving(
				store.leavingDrops(projection.get(), row.key) || pageDrops(),
				convCalled(row),
				() => browser.aboutConversation("about", true),
				() => session.actions.run("leaveConversation", [row.persistId]),
			);
		},
		watchHere: async () => {
			const row = active();
			if (row?.type !== "room" || !canWatchInstead(row)) return cannotWatchHere;
			const refusal = await rooms.watchRoom(row.key);
			return refusal === "" ? null : refusal;
		},
		directMessage: async (who) => {
			const id = directory();
			if (id == null) return notOnADirectory;
			const said = await openDm(who, id, keepsPage);
			return said === "" ? null : said;
		},
		setTheme: browser.setTheme,
		// Both open beside the conversation on screen, so neither follows a
		// reader who has left the one that asked.
		showRoster: (shown) => {
			if (onScreen()) browser.showRoster(shown);
		},
		aboutConversation: () => {
			if (attending()) browser.aboutConversation();
		},
		clearHere: () => store.clearHistory(projection, conv.key),
		ignore: async (name) => {
			await session.actions.run("setIgnoredName", [name, "true"]);
		},
		unignore: async (name) => {
			const held = projection.get().ignored.has(name.toLowerCase());
			await session.actions.run("setIgnoredName", [name, "false"]);
			return held;
		},
		ignored: () => [...projection.get().ignored].sort(),
		editLast: (text) => edit("editLine", text),
		withdrawLast: () => edit("withdrawLine"),
		setSubject: async (description, link) => {
			const row = selected();
			if (row?.kind !== "room" || row.subject == null) return noSubjectOffered;
			await session.actions.run(
				"setRoomSubject",
				link === undefined ? [row.id, description] : [row.id, description, link],
			);
			return null;
		},
		setAway: async (text) => {
			const row = selected();
			if (row?.kind !== "room") return noRoomToSayThatIn;
			await session.actions.run("setEffectiveStanding", [row.id, text]);
			return null;
		},
		invite: (who) => {
			const live = active();
			const row = selected();
			if (live?.type !== "room" || row?.kind !== "room") return Promise.resolve(noRoomToHandOver);
			// A seat in the room is not the room. Joining a listed room by name
			// seats the member; the room itself is held by whoever made it or
			// was handed it, and only that reference can cross to somebody.
			if (row.access == null) {
				return Promise.resolve(inviteWithoutTheRoom(live.id, live.policy.visibility === "listed"));
			}
			return unlessUnregistered(who, () => session.actions.invite(row, who));
		},
		kick: async (who) => {
			const row = active();
			if (row?.type !== "room") return noRoomToModerate;
			// The catalog hides /kick from a member the room handed no steward
			// capability, but typing it still reaches here. Possession is the
			// permission, so a session without it is told that, not refused by
			// the room in words meant for a moderator.
			if (!row.grants.has("steward")) return kickWithoutModerator;
			const refusal = await rooms.askRoomMemberOut(row.key, who);
			return refusal === "" ? null : refusal;
		},
		steward: async (link) => {
			const row = active();
			if (row?.type !== "room") return noRoomToModerate;
			const refusal = await rooms.stewardRoom(row.key, link);
			if (refusal !== "") return refusal;
			const held = await roomBearer(session, row, "steward");
			powers.say(held == null ? moderatorLinkTaken(row.id) : moderatorLinkLine(row.id, held), row.key);
			return null;
		},
		roomLink: async (name) => {
			const here = active();
			if (here?.type !== "room") return noRoomToLink;
			const target = name == null || name.toLowerCase() === here.id.toLowerCase() ? here : roomNamed(here, name);
			if (target == null) return linkRoomNotJoined(name ?? here.id);
			if (!session.permits("shareCustody")) return linksNotShownHere;
			// A room handed over by /invite is held as a live reference with no
			// link text behind it, so the question is whether a link can be read,
			// not whether the row holds access. Minting is the room manager's, and
			// only for the room it is typed in. Anyone else holds a seat, or the
			// handed room, and the card says the same.
			let link = await roomBearer(session, target, "link");
			if (link == null) {
				if (target !== here) return linkNotHeldFor(target.id);
				if (target.managerToken == null) {
					return target.linkToken == null ? roomLinkNoneHint : roomLinkHandedHint;
				}
				const refusal = await rooms.createRoomLink(target.key);
				if (refusal !== "") return refusal;
				link = await roomBearer(session, target, "link");
				if (link == null) return roomLinkNoneHint;
			}
			powers.say(roomLinkLine(target.id, link), here.key);
			return null;
		},
		you: () => {
			const id = directory();
			return id == null ? "" : store.dirNick(projection, id);
		},
		standingHere: () => {
			const row = active();
			return row?.type === "room" ? store.standingFor(projection, row.key) : "";
		},
		granted: () => commandGrants(active()),
		liveRooms: () => liveRoomCounts(projection.get().dirs.get(conv.dir)?.liveRooms ?? new Map()),
		roster: (key) => {
			const row = key == null ? active() : store.getConv(projection, key);
			// A direct line has one person on the other end. Whether the line is
			// live is what this window knows of them.
			if (row?.type === "dm") {
				return [{ name: row.id, online: row.line.state === "live", away: "", reachable: true }];
			}
			if (row?.type !== "room") return [];
			const reachable = projection.get().dirs.get(row.dir)?.dmablePeers;
			return [...store.membersOf(projection, row.key)].map(([name, standing]) => ({
				name,
				online: standing.online,
				away: standing.away,
				profile: standing.profile,
				reachable: reachable?.has(name.toLowerCase()) === true,
			}));
		},
		directories: () =>
			[...projection.get().dirs.values()].map((row) => ({
				address: row.address,
				name: directoryName(row.id, projection.get().homeDirectory),
				nick: row.nick,
				standing: store.standingOn(projection, row.id),
				rooms: liveRoomCounts(row.liveRooms),
				joined: [...projection.get().convs.values()].flatMap((conv) =>
					conv.type === "room" && conv.dir === row.id ? [roomCalled(conv.id, conv.held)] : []
				),
				connected: row.session === "connected",
			})),
		quitDirectory: async () => {
			const id = directory();
			if (id == null) return noDirectoryToGiveBack;
			return await leaving(
				store.leavingDropsOn(projection.get(), id) || pageDrops(),
				directoryName(id, projection.get().homeDirectory),
				() => browser.aboutDirectory(id, true),
				() => session.actions.run("leaveDirectory", [id]),
			);
		},
	};
	return powers;
}
