// The directory: the object a rooms peer fetches by name, and everything it
// answers.
//
// Rooms are opened and entered here, names are registered here, and the
// introduction that opens a direct line is asked for here. The directory
// carries none of the conversation. It hands out references and then steps out,
// so most of this file arranges a meeting instead of relaying anything: an
// inbox created for one peer, or a handoff redeemed by dialing that peer.

import { Ref, retainCleanupFailures, retainSecondaryFailure } from "@glowcap/runtime";
import type { Argument, Session } from "@glowcap/runtime";
import type { RoomsDirectoryDial } from "./locator.ts";
import { INTRODUCTION_TIMEOUT_MS, REQUEST_TIMEOUT_MS } from "../generated/application_data.ts";
import type { RoomPolicy } from "../room/policy.ts";
import { DIRECTORY, ENTER, INTRODUCE, LINK, LIST_PUBLICATIONS, NOTIFY, OPEN, WATCH_PUBLICATIONS } from "../protocol.ts";
import { ask, askRef } from "./ask.ts";
import { type DirectoryRegisterOptions, DirectoryRegistration } from "./directory_registration.ts";
import {
	parseDirectoryWatchSnapshot,
	parseRegistrationId,
	parseRoomPage,
	readRoomEvent,
	type RoomEvent,
	type RoomInfo,
	type RoomPage,
} from "../directory_publications.ts";
import { parseRoomsSturdyref } from "./locator.ts";
import {
	refuseCapabilityArguments,
	releaseCapabilityArguments,
	releaseUnclaimedCapabilityArguments,
} from "./argument_custody.ts";
import { openManagedRoom } from "./managed_room.ts";
import { claimCapabilityWithin } from "./capability_cleanup.ts";
import { claimWithin } from "./deadline.ts";

/** The directory of rooms: the server's published object. Connect to it,
 * then `open` a new room or `enter` an existing one. Each returns a reference
 * to that room. Both mirror the wire: `open` rejects if the name is taken, and
 * `enter` rejects if there is no such room. `list` and `watch` are discovery:
 * the rooms that have people in them, as a page at a time or a live feed. The
 * directory owns the connection, and `close` ends it when the session ends. */
export class Directory {
	readonly session: Session;
	#directory: Ref;
	readonly #serving: Promise<void>;
	readonly #localRefs = new Set<Ref>();
	#retainedFailure: unknown | null = null;
	readonly #registration: DirectoryRegistration;
	#closePromise: Promise<void> | null = null;
	readonly #lifetime = new AbortController();

	private constructor(session: Session, directory: Ref, serving: Promise<void>) {
		this.session = session;
		this.#directory = directory;
		this.#serving = serving;
		this.#registration = new DirectoryRegistration(
			session,
			directory,
			(ref) => this.#releaseLocal(ref),
		);
	}

	/** Dial `locator`, start serving, and fetch the directory by name. The caller
	 * supplies a dialer bound to the Runtime that owns its identity and transport
	 * composition. */
	static async connect(
		locator: string,
		dial: RoomsDirectoryDial,
	): Promise<Directory> {
		const reached = await dial(locator);
		const session = "session" in reached ? reached.session : reached;
		const routedDirectory = "session" in reached ? reached.directory : null;
		// Start the inbound loop before fetching, so the fetch's resolution arrives.
		const serving = session.serve();
		// tolerant: a Directory owns this promise and observes it at close, so
		// nothing is lost here. This handler only keeps a transport fault before
		// then from surfacing as an unhandled rejection.
		void serving.catch(() => {});
		try {
			const directory = routedDirectory ?? await claimCapabilityWithin(
				session,
				session.fetch(DIRECTORY),
				"the Rooms peer did not answer fetching its directory",
				REQUEST_TIMEOUT_MS,
			);
			return new Directory(session, directory, serving);
		} catch (error) {
			await retainCleanupFailures(error, [
				() => session.close(),
				() => serving,
			]);
			throw error;
		}
	}

	#releaseLocal(ref: Ref): void {
		try {
			this.session.release(ref);
			this.#localRefs.delete(ref);
		} catch (error) {
			// The Directory remains the owner and retries at close. A successful
			// remote adoption is not turned into a false operation failure.
			this.#localRefs.add(ref);
			this.#retainedFailure = this.#retainedFailure === null
				? error
				: retainSecondaryFailure(this.#retainedFailure, error);
		}
	}

	/** Create a new room and return a reference to it. The room takes the
	 * name, so this rejects if that name is taken. */
	open(name: string): Promise<Ref> {
		return askRef(
			this.session,
			this.#directory,
			OPEN,
			[name],
			`the directory did not answer opening "${name}"`,
			`the directory answered opening "${name}" without a room capability`,
		);
	}

	/** Create a room with its separate, passable management capability. The
	 * two-stage bootstrap settles persistence before exposing either sturdyref.
	 * Baseline `open` is room-only. */
	openManaged(
		name: string,
		options: { policy?: RoomPolicy; roomId?: string } = {},
	): Promise<{ room: Ref; roomLink: string; managerLink: string }> {
		return openManagedRoom(this.session, this.#directory, name, options);
	}

	/** Return a reference to an existing room. Rejects if there is no such room. */
	enter(name: string): Promise<Ref> {
		return askRef(
			this.session,
			this.#directory,
			ENTER,
			[name],
			`the directory did not answer entering "${name}"`,
			`the directory answered entering "${name}" without a room capability`,
		);
	}

	/** The stable room sturdyref this directory created. The room Host authors
	 * both its durable authority and the location current for this session, so a
	 * client cannot splice that authority onto a stale route. */
	async link(name: string): Promise<string> {
		const sturdyref = await ask(
			this.session,
			this.#directory,
			LINK,
			[name],
			`the directory did not answer linking "${name}"`,
		);
		if (typeof sturdyref !== "string" || sturdyref.length === 0) {
			throw new Error(`link("${name}") did not return a sturdyref`);
		}
		parseRoomsSturdyref(sturdyref);
		return sturdyref;
	}

	/** One page of the live rooms, the ones with people in them. Pass the
	 * page's `next` to read the page after it. */
	async list(cursor?: string | null): Promise<RoomPage> {
		return parseRoomPage(
			await ask(
				this.session,
				this.#directory,
				LIST_PUBLICATIONS,
				cursor == null ? [] : [cursor],
				"the directory did not answer its room list",
			),
		);
	}

	/** Follow the live room list: spawn an observer the directory calls back with
	 * each change, register it, and return the current snapshot as a baseline.
	 * `onEvent` then fires on every open/close/count change. */
	async watch(onEvent: (event: RoomEvent) => void): Promise<RoomInfo[]> {
		const observer = this.session.spawn((verb, args) => {
			releaseUnclaimedCapabilityArguments(
				this.session,
				args,
				"the directory watch inbox could not return an unexpected capability",
			);
			if (verb !== NOTIFY) throw new Error(`watch inbox has no method ${verb}`);
			const event = readRoomEvent(args);
			if (event !== null) onEvent(event);
			return null;
		});
		try {
			const raw = await ask(
				this.session,
				this.#directory,
				WATCH_PUBLICATIONS,
				[observer],
				"the directory did not answer watching its rooms",
			);
			const snapshot = parseDirectoryWatchSnapshot(raw);
			for (const peer of snapshot.peers) {
				onEvent({
					kind: "registered",
					name: peer.name,
					registrationId: peer.registrationId,
					count: 1,
					entry: null,
				});
			}
			if (snapshot.omitted > 0) {
				onEvent({ kind: "truncated", name: "", count: snapshot.omitted, entry: null });
			}
			this.#releaseLocal(observer);
			return snapshot.rooms;
		} catch (error) {
			await retainCleanupFailures(error, [() => this.session.release(observer)]);
			throw error;
		}
	}

	/** Announce a member for DM introduce. `locator` is the listen address redeem
	 * should dial. Resolves from the committed registration result.
	 *
	 * `onMintInboxFor` fires when the directory needs an inbox for a named peer.
	 * Supply one to be reachable by direct message at all: without it every
	 * `introduce` aimed here stays pending. Answer it with `offerInbox`. */
	register(
		nick: string,
		locator: string,
		options: DirectoryRegisterOptions = {},
	): Promise<string> {
		return this.#registration.register(nick, locator, options);
	}

	async memberRegistration(peer: string): Promise<string> {
		return await this.#registration.memberRegistration(peer);
	}

	/** Introduce us to a member, returning both the member's `dm` reference and
	 * the direct `Session` the redeem dialed to reach it (`via`). Hosting a reply
	 * inbox on `via` and sending the DM over `via` lets the member answer us back
	 * over that same connection. That completes the introduction, and it is the
	 * only way a member can reach a caller (a browser, say) that cannot itself be
	 * dialed. An introduction may reuse an existing exporter session. `via`
	 * is null when the reply has no separate live exporter session. Requires
	 * a `register` first: the directory reads the asker's name off its
	 * registration, never from the message. Rejects if no member with that nick
	 * is registered. */
	async introduceVia(
		nick: string,
		expectedRegistrationId?: string,
	): Promise<{ dm: Ref; via: Session | null; registrationId: string }> {
		const registrationId = expectedRegistrationId ?? await this.memberRegistration(nick);
		const opening = crypto.randomUUID();
		parseRegistrationId(registrationId, `introduce("${nick}")`);
		return await this.#introduceOnce(nick, registrationId, opening);
	}

	async #introduceOnce(
		nick: string,
		expectedRegistrationId: string,
		opening: string,
	): Promise<{ dm: Ref; via: Session | null; registrationId: string }> {
		this.#lifetime.signal.throwIfAborted();
		const reply = await claimWithin(
			this.session.send(this.#directory, INTRODUCE, [nick, expectedRegistrationId, opening]),
			`introduce("${nick}") did not finish redeeming its handoff`,
			INTRODUCTION_TIMEOUT_MS,
			(late) => this.#releaseAbandonedRedeem(late),
			this.#lifetime.signal,
		);
		if (!(reply instanceof Ref)) {
			refuseCapabilityArguments(this.session, [reply], `introduce("${nick}") did not return a capability`);
		}
		let via: Session | null;
		try {
			this.#lifetime.signal.throwIfAborted();
			// Resolving the exporter claims its application session handle. Only
			// do that once a reader can take it. A late occurrence is releasable
			// through the Host without claiming or closing a shared session.
			via = this.session.host.exporterFor(reply);
		} catch (error) {
			await retainCleanupFailures(error, [() => this.session.release(reply)]);
			throw error;
		}
		return { dm: reply, via: via === this.session ? null : via, registrationId: expectedRegistrationId };
	}

	#releaseAbandonedRedeem(reply: Argument): void {
		const error = releaseCapabilityArguments(this.session, [reply]);
		if (error === null) return;
		if (this.#closePromise !== null) throw error;
		this.#retainedFailure = this.#retainedFailure === null
			? error
			: retainSecondaryFailure(this.#retainedFailure, error);
	}

	/** Offer the directory an inbox for one named peer, the answer to a
	 * `mintInboxFor` request. */
	async offerInbox(forNick: string, forRegistrationId: string, opening: string, inbox: Ref): Promise<void> {
		await this.#registration.offerInbox(forNick, forRegistrationId, opening, inbox);
	}

	/** Close the session, ending every room's `messages` stream. */
	close(): Promise<void> {
		if (this.#closePromise !== null) return this.#closePromise;
		this.#closePromise = this.#close();
		return this.#closePromise;
	}

	async #close(): Promise<void> {
		this.#lifetime.abort(new Error("the directory connection ended"));
		let failure: unknown | null = this.#retainedFailure;
		const observe = (error: unknown) => {
			failure = failure === null ? error : retainSecondaryFailure(failure, error);
		};
		const release = (ref: Ref) => {
			try {
				this.session.release(ref);
				this.#localRefs.delete(ref);
			} catch (error) {
				observe(error);
			}
		};
		for (const ref of [...this.#localRefs]) release(ref);
		release(this.#directory);
		const nameCap = await this.#registration.takeNameCapability();
		if (nameCap !== null) release(nameCap);
		try {
			await this.session.close();
		} catch (error) {
			observe(error);
		}
		try {
			await this.#serving;
		} catch (error) {
			observe(error);
		}
		if (failure !== null) throw failure;
	}
}
