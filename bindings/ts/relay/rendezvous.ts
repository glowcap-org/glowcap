// The cold-dial rendezvous (ADR-0034). A peer that cannot be dialed
// (a browser opens no listening socket) registers its keyed identity here
// together with a held inbound WebSocket. A dialer that names that identity is
// bridged onto the held socket, the mirror of the browser-dials-FFI leg
// (`webSocketRelay`): the relay matches an identity to a held socket and forwards
// bytes, still parsing nothing and holding no capability. The keyed handshake
// runs end to end between the dialer and the registered peer through two relay
// legs, and the relay is blind to both.
//
// One held socket carries one inbound session. A registered peer that wants to
// accept another cold-dial registers a fresh socket; a bridge consumes the held
// one, so the peer replenishes on activation. Admission (which identities may
// register and be dialed) is the embedder's policy, above this registry.

import type { RelayChannel } from "./relay.ts";
import { MAX_RELAY_WEBSOCKET_MESSAGE_BYTES, webSocketChannel } from "./ws_relay.ts";
import { FirstFailure } from "@glowcap/runtime/cleanup";
import { isKeyDesignator, recordProcessBindingFailure } from "@glowcap/runtime/transport";

/** A rendezvous table keyed by peer identity (the designator a `clear-keyed-tcp` /
 * iroh locator would name). Server-side state a relay embedder owns; the byte
 * plumbing stays in `webSocketChannel` / `webSocketRelay`, so this holds only
 * the identity→channels map. An embedder bridges a dialer by `take`-ing a held
 * channel and piping the dialer to it (the channel already buffers the accept
 * side's early hello).
 *
 * Each identity holds a FIFO *queue* of inbound sockets, not one, so a peer can
 * keep a small pool of registrations ready and two cold-dials that race do not
 * fight over one socket: `register` appends, `take` pops the oldest, and a
 * socket that closes drops itself out of the queue wherever it sits. A queue
 * rather than a single evicting slot is also why a re-registration never
 * closes a live sibling: registering the same identity adds capacity, it does
 * not tear down the peer's other held sockets.
 *
 * Admission (which identities may register at all) is the embedder's policy,
 * above this table. The relay is byte-transparent, so it cannot verify a
 * registrant holds the private key for the identity it names; the keyed
 * handshake still blocks impersonation (a squatter cannot complete it), but
 * flooding an identity's queue is an availability lever the embedder governs
 * as it governs the dial allow-list. */
export class Rendezvous {
	// A FIFO queue of held inbound sockets per registered identity, each already
	// wrapped as a buffering channel (see `register`). Empty queues are pruned,
	// so a key present in the map always has at least one entry.
	#held = new Map<string, Held[]>();
	#heldCount = 0;
	#closePromise: Promise<void> | null = null;

	static #socketClosing(socket: WebSocket): boolean {
		return Number(socket.readyState) >= WebSocket.CLOSING;
	}

	/** Append `socket` to `designator`'s queue of inbound accept sockets. The
	 * socket is wrapped as a `RelayChannel` *now*, not at bridge time, so its
	 * inbound buffers from the instant of registration: a browser peer's accept
	 * side sends its signed `op:start-session` as soon as its socket opens, well
	 * before any dialer is bridged onto it, and those early bytes must be
	 * captured or the dialer waits forever for a hello it never sees. The socket
	 * stays charged to the registration limit until close completes. Only
	 * live registrations can be handed to a dialer. */
	register(designator: string, socket: WebSocket): boolean {
		if (
			!isKeyDesignator(designator) ||
			this.#closePromise !== null ||
			Rendezvous.#socketClosing(socket)
		) return false;
		const entry: Held = {
			designator,
			socket,
			channel: webSocketChannel(socket, {
				inboundHighWaterBytes: MAX_RELAY_WEBSOCKET_MESSAGE_BYTES,
			}),
			onDrop: () => this.#drop(entry),
		};
		socket.addEventListener("close", entry.onDrop);
		socket.addEventListener("error", entry.onDrop);
		if (Rendezvous.#socketClosing(socket) || this.#closePromise !== null) {
			this.#closeHeld(entry, "relay.rendezvous.register.rollback");
			return false;
		}
		const queue = this.#held.get(designator);
		if (queue) queue.push(entry);
		else this.#held.set(designator, [entry]);
		this.#heldCount++;
		return true;
	}

	// An error may precede physical close. Keep the slot charged while
	// the channel finishes and let shutdown join the same close promise.
	#drop(entry: Held): void {
		const closed = this.#closeHeld(entry, "relay.rendezvous.registration.close");
		if (entry.socket.readyState === WebSocket.CLOSED) {
			this.#remove(entry);
		} else {
			const release = () => this.#remove(entry);
			void closed.then(release, release);
		}
	}

	#remove(entry: Held): void {
		const queue = this.#held.get(entry.designator);
		if (!queue) return;
		const at = queue.indexOf(entry);
		if (at < 0) return;
		if (at === 0) queue.shift();
		else queue.splice(at, 1);
		this.#heldCount--;
		if (queue.length === 0) this.#held.delete(entry.designator);
	}

	#detach(entry: Held): void {
		entry.socket.removeEventListener("close", entry.onDrop);
		entry.socket.removeEventListener("error", entry.onDrop);
	}

	#closeHeld(entry: Held, operation: string): Promise<void> {
		if (entry.closing) return entry.closing;
		this.#detach(entry);
		const closed = entry.channel.close();
		entry.closing = closed;
		void closed.catch((error) => recordProcessBindingFailure(operation, error));
		return closed;
	}

	// A channel can enter CLOSING before the close event removes it.
	// CONNECTING is eligible because the channel waits for open on write.
	#next(designator: string): Held | undefined {
		return this.#held.get(designator)?.find((entry) => !entry.closing && !Rendezvous.#socketClosing(entry.socket));
	}

	/** Whether a dial can claim a registration now. */
	has(designator: string): boolean {
		return this.#next(designator) !== undefined;
	}

	/** Count sockets across identities for admission, including pending closes. */
	heldCount(): number {
		return this.#heldCount;
	}

	/** Number of held sockets for one identity. */
	heldFor(designator: string): number {
		return this.#held.get(designator)?.length ?? 0;
	}

	/** The identities registered (for a presence roster). */
	registered(): string[] {
		const ids: string[] = [];
		for (const id of this.#held.keys()) if (this.has(id)) ids.push(id);
		return ids;
	}

	/**
	 * Take (consume) the oldest held channel for `designator`, or undefined when
	 * none is held (the peer is not present). The caller pipes a dialer to the
	 * returned channel (already buffering the accept side's early hello);
	 * consuming it here means the registered peer replenishes with a fresh socket
	 * for the next cold-dial, so one held socket carries exactly one inbound
	 * session.
	 */
	take(designator: string): RelayChannel | undefined {
		if (!isKeyDesignator(designator)) return undefined;
		const entry = this.#next(designator);
		if (!entry) return undefined;
		this.#remove(entry);
		this.#detach(entry);
		return entry.channel;
	}

	/** Join every registration still owned by the registry. A channel
	 * already taken belongs to its relay session. */
	close(): Promise<void> {
		if (this.#closePromise) return this.#closePromise;
		// Socket callbacks can reenter close synchronously.
		const barrier = Promise.withResolvers<void>();
		this.#closePromise = barrier.promise;
		barrier.resolve(this.#shutdown());
		return barrier.promise;
	}

	async #shutdown(): Promise<void> {
		const closing: Promise<void>[] = [];
		const queues = this.#held;
		this.#held = new Map();
		this.#heldCount = 0;
		for (const queue of queues.values()) {
			for (const entry of queue) {
				closing.push(this.#closeHeld(entry, "relay.rendezvous.shutdown.close"));
			}
		}
		const failure = new FirstFailure();
		failure.addRejections(await Promise.allSettled(closing));
		failure.throwIfAny();
	}
}

/** One held registration: the raw socket (for identity and drop-on-close) and
 * the buffering channel a bridge pipes a dialer to. */
interface Held {
	designator: string;
	socket: WebSocket;
	channel: RelayChannel;
	onDrop: () => void;
	closing?: Promise<void>;
}
