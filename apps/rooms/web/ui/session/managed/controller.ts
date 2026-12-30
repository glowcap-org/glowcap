// Presentation gestures act through one managed viewer and its exact receipts.
import { conversationById } from "./conversation_lookup.ts";
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { RoomsBrowserController } from "../../controller/browser.ts";
import { heldNickname, nicknameChoice } from "../../join_nick.ts";
import type { JoinName, JoinNicknameIntent, JoinOutcome, RoomsSessionController } from "../../controller/session.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { AttachedSessionFiles } from "../attached_files.ts";
import type { PresentedFile } from "./files.ts";
import { browserDoors, directoryId } from "../../application.ts";
import { outcome } from "./outcome.ts";
import { dirAddress } from "../../page_bootstrap.ts";
import { type DirId, dirId } from "../../directory.ts";
import { relayAway } from "../../store/projection.ts";
import {
	askedRoom,
	asksPrivate,
	planJoinDestination,
	refusedJoinName,
	type RoomDestination,
	roomLinkDestination,
	typedRoomLink,
} from "../../joining.ts";
import {
	directoryUnreachable,
	doorBlocked,
	doorUnreachable,
	type FailureRewording,
	type FailureView,
	failureView,
	LocalRefusal,
	refusalText,
	relayUnreachable,
	renderFailure,
	reworded,
	transportBreak,
} from "../../../../lib/text/failure.ts";
import { localNetworkBlock } from "../../local_network.ts";
import { NO_SERVER, RoomsError, roomsErrorIn } from "../../../../lib/error_codes.ts";
import { SESSION_RESTORATION_FAILED } from "../../../../lib/failure_data.ts";
import { dmAddress, joinAddress, roomAddress } from "../../route_address.ts";
import {
	type AskedRoom,
	joinHeld,
	nickHeld,
	type RefusedJoin,
	rememberJoinRefusal,
	standingRefusedJoin,
	waitOver,
} from "../../admission_feedback.ts";
import { fileRefused } from "./named_room.ts";
import { roomRefused } from "../../../../lib/text/admission.ts";
import { managedComposer } from "./composer.ts";
import { roomEntries } from "./entering.ts";
import { gaveUp } from "./openings.ts";
import { managedRoomActions } from "./rooms.ts";
import { managedWorkspaceActions } from "./workspace.ts";
import { managedOperations } from "./operations.ts";
import { managedCommandPowers } from "./commands.ts";
import { coordinate } from "./model.ts";
import type { ManagedHistory } from "./history.ts";
import { managedArchiveReading } from "./archive_shares.ts";
import { notRegisteredForDirect } from "../../../../lib/text/commands.ts";
import { nameAskAccept, nameAskMessage, nameToAccept, nameToMessage } from "../../../../lib/text/join.ts";
import { openingNamed } from "./naming.ts";
import { directDirectoryUnavailable, directNoRegistration } from "../../../../lib/text/conversation.ts";
import {
	serverAskAfterDirect,
	serverAskAfterDoor,
	serverAskFor,
	serverNeedAddress,
	serverNeedDm,
	serverNeedHome,
} from "../../../../lib/text/session.ts";
import type { RoomPolicy } from "../../room_policy.ts";
import { TYPING_SOURCE } from "./typing.ts";

/** Where an act picks up after the reload a newly chosen Rooms server takes:
 * a page address, built only when the act is refused for want of one, or null
 * to reload where the page stands. */
type Resume = (() => string) | null;

/** The nickname a join typed, or none when the page offered it. */
const exactNick = (nick: JoinName): string | undefined =>
	nick.kind === "exact" && nick.name !== "" ? nick.name : undefined;

/** What a refused reach needed a Rooms server for: a blank address carries
 * the home directory's sentence as its detail, and any other address is one
 * this browser cannot open on its own. */
const serverNeedOf = (view: FailureView): string => view.detail === serverNeedHome ? serverNeedHome : serverNeedAddress;

/** Wait for the registration of directory `id` once its row is committed. The
 * row is the one the commit left in the session, so no read waits for a link. */
async function registeredAfter(
	after: Pick<ManagedRoomsSession, "current" | "directoryRegistered">,
	id: DirId,
	signal: AbortSignal | undefined,
): Promise<void> {
	const selected = after.current?.intent.directories.find((row) => row.id === id);
	if (signal?.aborted) return;
	if (selected == null) throw new LocalRefusal("directory-gone");
	await after.directoryRegistered(selected, signal);
}

export function createManagedController(
	page: RoomsPageContext,
	browser: Pick<RoomsBrowserController, "setTheme" | "showRoster" | "aboutConversation" | "aboutDirectory">,
	session: ManagedRoomsSession,
	files: AttachedSessionFiles<PresentedFile>,
	history: ManagedHistory,
	selfLocator: () => string | null = () => null,
): RoomsSessionController {
	const projection = page.projection;
	// The Rooms server this page uses is a fact on the page, held with the
	// directory it hosts, so an act reads what the page holds now. Its host is
	// what a person knows it by when it does not answer.
	const served = () => projection.get().server;
	const servedHost = () => {
		const server = served();
		return server == null ? null : new URL(server.base).host;
	};
	// An empty address means the home directory, else the served one, which a
	// page from a static host does not have. The join card's labels read the
	// same rule through `directoryDestinationContext`.
	const homeRow = () => session.current?.intent.directories.find((row) => row.home);
	const destinationOf = (address: string): { id: DirId | null; route: string } => {
		if (address !== "") return { id: directoryId(address), route: address };
		const home = homeRow();
		if (home == null) {
			const route = served()?.directory ?? "";
			return { id: directoryId(route), route };
		}
		// Home is held, so its identity is known even before its view is.
		const id = dirId(home.id);
		return { id, route: projection.get().dirs.get(id)?.address || home.id };
	};
	// A newly held directory becomes home by request, or by default in a session
	// with none. The default is the served directory, or on a page with no server
	// the first directory reached, since a blank address and a route that waits
	// on a directory would otherwise have nowhere to go.
	const takesHome = (route: string, requested: boolean): boolean =>
		requested || (route === (served()?.directory ?? route) && homeRow() == null);
	// A reach refused for want of a Rooms server is not said at all: the page
	// asks for one, and `resume` names the address the act picks up at after
	// the reload a chosen server takes, read only then. Any other failure Rooms
	// cannot name is said by its likeliest cause: the relay while it is not
	// answering, otherwise whatever the act was reaching for.
	const reachRefused = (host: string, detail: string): string =>
		(relayAway(projection.get().relay) ? relayUnreachable : directoryUnreachable)(host, detail);
	const explainedAs =
		(otherwise: (view: FailureView) => string) => (error: unknown, resume: Resume): string | null => {
			const view = failureView(error);
			if (view.code === NO_SERVER) {
				store.askServer(projection, resume?.() ?? null, serverAskFor(serverNeedOf(view)));
				return null;
			}
			const host = servedHost();
			// A held directory's saved access fails to restore only when the
			// directory cannot be reached.
			if (host != null && view.code === SESSION_RESTORATION_FAILED) return reachRefused(host, view.detail);
			if (view.code !== "unexpected") return renderFailure(view);
			return relayAway(projection.get().relay) && host != null
				? relayUnreachable(host, view.detail)
				: otherwise(view);
		};
	const explained = explainedAs(renderFailure);
	// A reach for a directory that broke on the way. Through a Rooms server,
	// the server or the directory is the cause. With none, the page dialed the
	// doors the address names, this browser's own first, and the dial reports
	// whichever door failed last, so the doors say what happened: this browser
	// standing between the page and the relay, else the relay not answering.
	// An address with doors only a server reaches asks for one, with the
	// relay's failure as the reason, since a server is the other way in.
	const unreached = async (error: unknown, resume: Resume, address: string): Promise<string | null> => {
		const view = failureView(error);
		const host = servedHost();
		const broke = transportBreak(error) ?? (view.code === SESSION_RESTORATION_FAILED ? view.detail : null);
		if (host != null) {
			// A route that broke on the way is said with the server it broke at.
			if (view.code !== "unexpected" && broke == null) return renderFailure(view);
			return reachRefused(host, view.detail);
		}
		if (view.code !== NO_SERVER && broke == null) return renderFailure(view);
		// A blank address on a page with no server is refused before any dial
		// and names no door, so a server is the only way.
		const doors = browserDoors(destinationOf(address).route);
		const relay = doors?.relay ?? null;
		const throughServer = doors?.throughServer ?? true;
		const blocked = relay == null ? null : await localNetworkBlock(relay);
		if (blocked === "prompt" || blocked === "denied") return doorBlocked(blocked, view.detail);
		const door = relay == null ? null : doorUnreachable("directory", relay.host, broke ?? "");
		if (throughServer) {
			store.askServer(
				projection,
				resume?.() ?? null,
				door == null ? serverAskFor(serverNeedOf(view)) : serverAskAfterDoor(door),
			);
			return null;
		}
		return door ?? renderFailure(view);
	};
	type Explain = (error: unknown, resume: Resume) => string | null;
	// A direct line reaches for a member.
	const DIRECT: FailureRewording = new Map([["peer-unreachable", "member-unreachable"]]);
	// What a direct line that did not open says, whoever asked for it. A name
	// nobody holds is said with the name. An introduction that was redeemed
	// and reached nobody, on a page with no Rooms server, has a route through
	// a server as the other way to that person, so the page asks for one, with
	// the conversation to come back to. With a server the Host already tried
	// every route it was given, so the failure is said as it is.
	const dmExplained = (peer: string): Explain => (error, resume) => {
		const view = failureView(error);
		if (view.code === "peer-offline") return notRegisteredForDirect(peer);
		if (view.code !== "peer-unreachable") return explained(error, resume);
		if (projection.get().server != null) return renderFailure(reworded(view, DIRECT));
		store.askServer(projection, resume?.() ?? null, serverAskAfterDirect(peer));
		return null;
	};
	const failure = (error: unknown, resume: Resume) => {
		const said = explained(error, resume);
		if (said != null) store.toast(projection, "failure", said);
	};
	// A verb settles when its work does and never rejects: the toast is where
	// its failure is told, so a control awaiting it only learns whether it was
	// done.
	const act = (work: Promise<unknown>, resume: Resume = null): Promise<boolean> =>
		work.then(() => true, (error: unknown) => {
			if (!gaveUp(error)) failure(error, resume);
			return false;
		});
	// A held conversation is on screen as soon as it is pressed, so one the
	// session refused to keep as its choice still shows.
	const shows = (key: string, opening: Promise<unknown>): Promise<boolean> =>
		opening.then(() => projection.get().activeKey === key);
	// A refused join is said on the sidebar's row, which offers it again. A
	// notice says what that row cannot: with the sidebar hidden, with nothing
	// kept to retry, or with a held room of that name standing in its place.
	const saysRefused = (directory: string, room: string, name: string, text: string): void => {
		const state = projection.get();
		if (store.railShown(state) && standingRefusedJoin(state, directory, room) != null) return;
		store.toast(projection, "failure", roomRefused(name, text));
	};
	// Settles to whether the room opened.
	const enterRoom = (
		work: Promise<unknown>,
		{ directory, room, asked }: Pick<RefusedJoin, "directory" | "room"> & { asked: AskedRoom | null },
		resume: Resume,
	): Promise<boolean> =>
		work.then(() => true, (error: unknown) => {
			if (gaveUp(error)) return false;
			const text = explained(error, resume);
			if (text == null) return false;
			fileRefused(projection, { directory, room, asked, text }, error);
			saysRefused(directory, room, room, text);
			return false;
		});
	// A verb whose control says its own refusal settles to it, or to nothing
	// when the work landed or the page asked for a server instead.
	const answered = (work: Promise<unknown>): Promise<string> =>
		work.then(() => "", (error: unknown) => {
			if (gaveUp(error)) return "";
			return explained(error, null) ?? "";
		});
	// A direct message needs this browser to have an address of its own.
	// Browser to browser, it has one with or without a Rooms server. Through
	// the Rooms server, the server is the address, so a page with none asks
	// for one before anything opens, with the conversation to come back to.
	const reachableForDm = (resume: () => string | null): boolean => {
		if (projection.get().server != null || (selfLocator() ?? "") !== "") return true;
		store.askServer(projection, resume(), serverAskFor(serverNeedDm));
		return false;
	};
	const messageAs = (peer: string) => ({ lead: nameToMessage(peer), act: nameAskMessage });
	// Opening a direct line by name, for a press and for `/msg` alike. Settles
	// to whether it opened and what a failure says. Nothing is said once the page
	// has asked for a Rooms server or the reader has gone elsewhere.
	const reachDm = (
		peer: string,
		at: DirId,
		keepsPage?: () => boolean,
	): Promise<{ opened: boolean; said: string }> => {
		const resume = () => dmAddress(peer);
		if (!reachableForDm(resume)) return Promise.resolve({ opened: false, said: "" });
		return session.openings.run(
			async (opening) => {
				await openingNamed(projection, session, at, messageAs(peer), opening);
				const id = await session.actions.direct(at, peer, undefined, opening);
				if (id != null) await opening.select(id);
			},
			{ kind: "direct", directory: at, peer },
			undefined,
			keepsPage,
		).then(() => ({ opened: true, said: "" }), (error: unknown) => {
			const left = gaveUp(error);
			return { opened: false, said: left ? "" : dmExplained(peer)(error, resume) ?? "" };
		});
	};
	const openDm = (peer: string, at = directory(), keepsPage?: () => boolean): Promise<string> =>
		reachDm(peer, at, keepsPage).then(({ said }) => said);
	const dirAddressOf = (id: DirId) => dirAddress(projection.get().dirs, id);
	const current = () => store.activeConv(projection);
	const run = (name: string, ...args: string[]) => session.actions.run(name, args);
	const directory = () => current()?.dir ?? dirId(homeRow()?.id ?? "");
	const roomActions = managedRoomActions(page, session);
	const { pick, make, namedRoom, enterByLink } = roomEntries(projection, session);
	const composer = managedComposer(
		page,
		session,
		(conv, keepsPage) =>
			managedCommandPowers(
				conv,
				page,
				browser,
				session,
				roomActions,
				pick,
				select,
				openDm,
				enterByLink,
				keepsPage,
			),
	);
	async function select(id: string): Promise<void> {
		session.openings.dismiss();
		const row = store.convByPersistId(projection, id);
		if (row != null) store.switchTo(projection, row.key);
		if (session.permits("interactWorkspace")) await session.navigation.select(id);
	}
	// A room address opens only a private room already held, so the one still to
	// be made picks up at the join card.
	const madeAt = (id: DirId, name: string, policy: RoomPolicy) => () =>
		policy.visibility === "secret"
			? joinAddress({ room: name, directory: dirAddressOf(id), private: true })
			: roomAddress(name, { directory: dirAddressOf(id) });
	async function reach(
		address: string,
		asked: JoinName,
		home: boolean,
		signal?: AbortSignal,
	): Promise<DirId> {
		const { id, route } = destinationOf(address);
		if (id == null) {
			// A blank address means the served directory, which a page with no
			// Rooms server has none of. The refusal carries the catalog's sentence
			// for that as its detail, so the ask it raises leads with it.
			if (address === "" && served() == null) throw new RoomsError(NO_SERVER, serverNeedHome);
			throw new LocalRefusal("not-directory");
		}
		const nick = nicknameChoice(projection.get().dirs.get(id), asked);
		const row = session.current?.intent.directories.find((row) => row.id === id);
		if (row == null) await session.actions.directory(id, route, nick, takesHome(route, home), signal);
		else {
			// A typed address re-routes a held directory when it is not the route
			// the directory is held through: the capability is fetched through the
			// typed doors and replaces the held one, which keeps its home mark and
			// takes it under the one rule a new directory does. A blank address,
			// or the held route again, changes the nickname at most.
			const reroute = address !== "" &&
				!(await session.request((workspace) => workspace.directoryRouteHeld(id, route)));
			if (signal?.aborted) return id;
			if (reroute) await session.actions.directory(id, route, nick, takesHome(route, home), signal);
			else if (asked.kind !== "none") await goBy(id, nick);
		}
		if (signal?.aborted) return id;
		store.openDir(projection, id, route);
		const nameless = asked.kind === "none" || (nick.kind === "exact" && nick.name === "");
		if (!nameless && !signal?.aborted) await registeredAfter(session, id, signal);
		// A directory already held takes home once it answers. One acquired just
		// now took it then.
		const held = session.current?.intent.directories.find((row) => row.id === id);
		if (home && held?.home === false && !signal?.aborted) await run("chooseHomeDirectory", id);
		return id;
	}
	/** Go by `asked` in directory `id`, which this session holds. */
	async function goBy(id: DirId, asked: JoinNicknameIntent): Promise<void> {
		const [name, allocation] = asked.kind === "exact" ? [asked.name, "exact"] : [asked.base, "automatic"];
		const row = session.current?.intent.directories.find((held) => held.id === id);
		if (row?.nick !== name || row.nickAllocation !== allocation) {
			await run("chooseDirectoryNickname", id, name, allocation);
		}
	}
	const controller: RoomsSessionController = {
		...composer,
		...roomActions,
		...managedWorkspaceActions(page, session, () => history.refresh()),
		...managedOperations(page, session),
		...managedArchiveReading(page, session, files),
		pickRoom: (id, name, key) => {
			const row = key == null ? null : store.getConv(projection, key);
			const resume = () => roomAddress(name, { directory: dirAddressOf(id) });
			// A room still to be joined shows the wait its directory asked for.
			if (row?.type === "room" && row.membership.state !== "joined") joinHeld(projection, row.dir, row.id);
			return row != null && row.type !== "directory"
				? shows(row.key, act(select(row.persistId), resume))
				: enterRoom(pick(id, name), { directory: id, room: name, asked: null }, resume);
		},
		openManagedRoom: (id, name, policy) =>
			enterRoom(
				make(id, name, policy),
				{ directory: id, room: name, asked: { policy } },
				madeAt(id, name, policy),
			),
		acceptInvite: (id) =>
			answered(
				session.openings.run(async (opening) => {
					const offered = session.current?.intent.invitations.find((row) => row.id === id);
					if (offered != null) {
						const asks = { lead: nameToAccept(offered.label), act: nameAskAccept };
						await openingNamed(projection, session, dirId(offered.directory), asks, opening);
					}
					await opening.select(await session.actions.acceptInvitation(id));
				}),
			),
		declineInvite: (id) => answered(run("dismissInvitation", id)),
		leaveRoom: (key) => {
			const row = store.getConv(projection, key);
			if (row?.type !== "room") return Promise.resolve();
			return run("leaveConversation", row.persistId).then(() => undefined);
		},
		leaveDirectory: (id) => run("leaveDirectory", id).then(() => undefined),
		openConv: (key) => {
			const row = store.getConv(projection, key);
			if (row?.type === "directory") store.switchTo(projection, key);
			return row != null && row.type !== "directory" ? select(row.persistId) : Promise.resolve();
		},
		showConv: (key) => shows(key, act(controller.openConv(key))),
		closeDm: (row) => {
			session.openings.dismiss(row.key);
			return run("leaveConversation", row.persistId).then(() => undefined);
		},
		endConv: () => {
			const row = current();
			if (row?.type === "directory") store.dismissDirectoryView(projection, row.key);
			if (row == null || row.type === "directory") return Promise.resolve("");
			session.openings.dismiss(row.key);
			return answered(run("leaveConversation", row.persistId));
		},
		releaseNick: (id) => outcome(() => run("chooseDirectoryNickname", id, "", "exact")),
		takeName: (id, asked, signal) =>
			outcome(async () => {
				await goBy(id, asked);
				await registeredAfter(session, id, signal);
			}),
		chooseHomeDirectory: (id) =>
			outcome(async () => {
				const route = served()?.directory;
				const held = session.current?.intent.directories.some((row) => row.id === id);
				// The served directory can be chosen before this session holds it, and
				// opens as it does in a new session, claiming no nickname.
				if (id != null && !held && route != null && directoryId(route) === id) {
					await session.actions.directory(id, route, { kind: "exact", name: "" }, true);
				} else await run("chooseHomeDirectory", id ?? "");
			}),
		dirAddress: dirAddressOf,
		directoryId,
		join: (destination: RoomDestination, nick, { home = false, signal } = {}) => {
			// Where the act picks up after a reload, read from what was typed
			// rather than the plan, which refuses a link that is not a room's.
			const asked = { destination, nick };
			const linked = typedRoomLink(destination.address, destination.room);
			const secret = asksPrivate(destination);
			const resume = () =>
				joinAddress({
					room: linked === null ? destination.room : linked.label || undefined,
					address: (linked === null ? destination.address : linked.link) || undefined,
					nick: exactNick(nick),
					private: secret,
				});
			return session.openings.run(
				async (opening): Promise<JoinOutcome> => {
					const signal = opening.signal;
					signal.throwIfAborted();
					const plan = planJoinDestination(destination);
					if (plan.kind === "room-link") {
						const by = { destination: { ...destination, address: plan.link, room: plan.label }, nick };
						const id = await enterByLink(by, takesHome(plan.address, false), opening);
						store.openDir(projection, id, plan.address);
						return { ok: true };
					}
					const id = await reach(plan.address, nick, home, signal);
					signal.throwIfAborted();
					await namedRoom(id, plan.room, plan.policy, opening, asked);
					if (!signal.aborted) {
						store.remember(projection, {
							room: plan.room,
							address: plan.address,
							...(nick.kind !== "none" && { nick: nick.kind === "exact" ? nick.name : nick.base }),
						});
					}
					return { ok: true };
				},
				null,
				signal,
			).catch(async (error): Promise<JoinOutcome> => {
				if (signal?.aborted || gaveUp(error)) {
					return { ok: false, code: null, text: "" };
				}
				const id = linked === null
					? destinationOf(destination.address).id ?? ""
					: roomLinkDestination(linked.link, linked.label)?.directory ?? "";
				// A typed address was dialed on the way to its room, so a break is
				// said by the door it took. A room link names its directory itself.
				const said = linked === null
					? await unreached(error, resume, destination.address)
					: explained(error, resume);
				const room = askedRoom(destination);
				if (said != null) fileRefused(projection, { directory: id, room, asked, text: said }, error);
				return {
					ok: false,
					code: roomsErrorIn(error)?.code ?? null,
					failure: roomsErrorIn(error) ?? undefined,
					text: said ?? "",
				};
			});
		},
		retryJoin: async (join) => {
			const { room, asked } = join;
			const at = dirId(join.directory);
			if (asked == null) return await controller.pickRoom(at, room);
			if ("policy" in asked) return await controller.openManagedRoom(at, room, asked.policy);
			// A blank address meant home when it was asked. The retry goes to the
			// directory that refused it, whichever is home now.
			const { destination } = asked;
			// A nickname the reader changed since is the one they go by there.
			const now = nickHeld(projection, at);
			const held = projection.get().dirs.get(at);
			const same = asked.nick.kind === "none" || held == null || now === "" || now === join.heldNick;
			const nick = same ? asked.nick : heldNickname(held);
			const moved = destination.address === "" && destinationOf("").id !== at;
			const outcome = await controller.join(
				moved ? { ...destination, address: dirAddressOf(at) } : destination,
				nick,
			);
			if (outcome.ok) store.joinSpent(projection, destination);
			else if (outcome.text !== "") {
				saysRefused(at, room, refusedJoinName(join), outcome.text);
			}
			return outcome.ok;
		},
		reachDirectory: async (address, nick, { home = false, signal } = {}) => {
			if (signal?.aborted) return "";
			const resume = () => joinAddress({ address: address || undefined, nick: exactNick(nick) });
			try {
				const id = await session.openings.run(
					(opening) => reach(address, nick, home, opening.signal),
					null,
					signal,
				);
				waitOver(projection, id);
				return "";
			} catch (error) {
				if (gaveUp(error)) return "";
				const said = await unreached(error, resume, address);
				if (said == null) return "";
				rememberJoinRefusal(projection, destinationOf(address).id ?? "", "", error);
				return said;
			}
		},
		startDm: (peer) =>
			reachDm(peer, directory()).then(({ opened, said }) => {
				if (said !== "") store.toast(projection, "failure", said);
				return opened;
			}),
		recoverDm: (key) => {
			const row = store.getConv(projection, key);
			if (row?.type === "dm" && row.line.state === "uncertain") {
				// An opening whose outcome is unknown is retried as it stands.
				return session.actions.retryMembership(row.persistId).then(
					() => "",
					(error) => explained(error, null) ?? "",
				);
			}
			if (row?.type !== "dm" || row.peerRegistrationId === "") return Promise.resolve(directNoRegistration);
			const { dir, id: peer, peerRegistrationId: registration } = row;
			const resume = () => dmAddress(peer);
			if (!reachableForDm(resume)) return Promise.resolve("");
			return session.openings.run(
				async (opening) => {
					await openingNamed(projection, session, dir, messageAs(peer), opening);
					const directory = session.current?.intent.directories.find((held) => held.id === dir);
					if (directory == null) return directDirectoryUnavailable;
					await session.directoryRegistered(directory, opening.signal);
					opening.signal.throwIfAborted();
					const next = await session.actions.direct(dir, peer, registration, opening);
					if (next != null) await opening.select(next);
					return "";
				},
				null,
				undefined,
				() => projection.get().activeKey !== key,
				key,
			).catch((error) => gaveUp(error) ? "" : dmExplained(peer)(error, resume) ?? "");
		},
		stopReconnect: (key) => session.openings.dismiss(key),
		openFile: (key, id) => files.open(key, id),
		openViewer: (key, id) => files.openViewer(key, id),
		stepViewer: (direction) => files.stepViewer(direction),
		setTyping: (key, on) => {
			const row = store.getConv(projection, key);
			if (row == null || row.type === "directory") return;
			const intent = conversationById(session.current, row.persistId);
			const selected = intent?.kind === "room" && intent.seat != null
				? coordinate("roomSeat", intent.seat)
				: intent?.kind === "direct" && intent.access != null
				? coordinate("directAccess", intent.access)
				: null;
			if (selected == null) return;
			void session.typing.set(row.persistId, selected, on).catch((error: unknown) => {
				store.noteTrouble(projection, TYPING_SOURCE, refusalText(error));
			});
		},
		setStanding: (value) => run("setStanding", value).then(() => undefined),
		setDirStanding: (id, value) =>
			(value == null ? run("setDirectoryStanding", id) : run("setDirectoryStanding", id, value)).then(() =>
				undefined
			),
		setRoomProfile: async (key, kind, about) => {
			const row = store.getConv(projection, key);
			if (row?.type !== "room") throw new LocalRefusal("room-gone");
			await run("setRoomProfile", row.persistId, kind, about);
		},
		setRoomStanding: (key, value) => {
			const row = store.getConv(projection, key);
			if (row?.type !== "room") return Promise.resolve();
			return (value == null
				? run("setRoomStanding", row.persistId)
				: run("setRoomStanding", row.persistId, value)).then(() => undefined);
		},
	};
	return controller;
}
