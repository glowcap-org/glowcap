// What a browser WebRTC dial and accept share: the signaling contract, the
// exchange ids, and the bring-up that runs one `RtcPeer` from its first
// candidate to a keyed session.

import { CLOSED } from "@glowcap/abi";
import {
	type Channel,
	GlowcapError,
	type Host,
	retainSecondaryFailure,
	secondaryFailureCount,
	type Session,
	SignalingSendOwner,
} from "@glowcap/runtime";
import { abortable } from "@glowcap/runtime/transport";
import { RtcPeer } from "./peer.ts";
import { assertSignalBytes } from "./signal.ts";

/** The peer one exchange is with. `introducer` is the designator of the
 * session that handed over the reference a dial follows, so the application
 * can carry signaling through the party that knows the peer. It is `null` for
 * an accept, for a dial the application started itself, and for one whose
 * introducing session signed no designator. */
export interface SignalingTarget {
	readonly designator: string;
	readonly introducer: string | null;
}

/** How the application carries signaling to the peer a `SignalingTarget`
 * names. The library calls these from its own steps, so none may block. The
 * same authority serves a browser connector and listener and the Deno driver.
 *
 * Every call names its exchange by id, an unsigned 64-bit number that is
 * unique among the exchanges the authority serves. The calls that open an
 * exchange's route (`offer`, `answer`, and `onCandidate`) also name its
 * target. `candidate` takes only the id.
 *
 * For one dial, `onCandidate` is called first, then `offer`, then `candidate`
 * for each local candidate, all with the same exchange. For one accept,
 * `answer` carries the SDP answer to the offerer whose offer the listener
 * took, and `onCandidate` and `candidate` run as for a dial. A dial never
 * calls `answer`, and an accept never calls `offer`, so an authority that
 * only dials or only answers leaves the other out.
 *
 * A failed `answer` or `candidate` send ends a pending exchange. A failure
 * reported after handoff goes to the Host's diagnostics. The far peer may trickle candidates before `onCandidate`
 * subscribes, so the authority buffers what arrives for an exchange until its
 * sink exists.
 *
 * Candidates route by exchange id, so a dial to a peer and that peer's own
 * offer run side by side as two exchanges. CapTP's crossed-hellos rule keeps
 * one session. */
export interface SignalingAuthority {
	offer(exchange: bigint, target: SignalingTarget, sdp: string): Promise<string>;
	answer(exchange: bigint, target: SignalingTarget, sdp: string): void | Promise<void>;
	candidate(exchange: bigint, ice: string): void | Promise<void>;
	/** The returned function releases the subscription synchronously. */
	onCandidate(exchange: bigint, target: SignalingTarget, sink: (ice: string) => void): () => void;
}

/** How a browser peer gathers candidates. */
export interface PeerOptions {
	/** ICE servers (STUN/TURN) this side offers candidates through. Omitted or
	 * empty gathers host candidates only, which reach a peer on the same network
	 * and no other. A source is asked once per connection so short-lived TURN
	 * credentials are never frozen when the connector or listener is made. The
	 * far side must be given the same kind of reach, or only one of the two can
	 * describe itself in terms the other can dial. The source receives the
	 * exchange's cancellation signal when the caller supplies one. */
	iceServers?: RTCIceServer[] | ((signal?: AbortSignal) => Promise<RTCIceServer[]>);
}

/** Deliver one remote ICE candidate. The signaling owner decides whether a
 * late refusal is terminal, and this never suppresses it. */
export async function acceptRemoteCandidate(
	peer: { addRemoteCandidate(candidate: RTCIceCandidateInit): Promise<void> },
	ice: string,
): Promise<void> {
	await peer.addRemoteCandidate(JSON.parse(assertSignalBytes("signaling message", ice)));
}

// The next exchange id. One counter serves every connector and listener in the
// module, so ids are unique across all that share an authority.
let nextExchange = 1n;

/** Mint an id for one browser exchange. The Deno driver takes its ids from the
 * C library instead. */
export function mintExchange(): bigint {
	return nextExchange++;
}

/** The steps that differ between a dial and an accept. */
export interface Negotiation {
	/** Which side creates the channel and the offer. */
	readonly offerer: boolean;
	/** Exchange descriptions with the far peer. Give `step` each effect to
	 * start so it can check for cancellation before invoking it and account
	 * for any late settlement. */
	negotiate(
		peer: RtcPeer,
		step: <T>(work: () => T | Promise<T>, name: string) => Promise<T>,
		sends: SignalingSendOwner,
	): Promise<void>;
	/** Called once the DataChannel opens, before the handshake starts. */
	opened?(): void;
	/** Run the keyed handshake over the open channel. */
	establish(channel: Channel): Promise<Session>;
}

function isDefaultAbort(reason: unknown): boolean {
	try {
		return reason instanceof DOMException && reason.name === "AbortError";
	} catch {
		return false;
	}
}

function isCleanChannelClose(error: unknown): boolean {
	try {
		return GlowcapError.is(error) && error.code === CLOSED && secondaryFailureCount(error) === 0;
	} catch {
		return false;
	}
}

/** Run one exchange from subscription to keyed session. Candidates flow both
 * ways through `signaling` under `exchange` while `negotiation` trades the
 * descriptions. Aborting `signal` cancels the bring-up and closes the peer,
 * and any failure closes it too. A late settlement of a cancelled step is
 * kept as a callerless failure on `host` if it differs from the expected
 * cancellation. The exchange ends when the keyed session exists, so the
 * refusal of a candidate send still in flight then is kept the same way. */
export async function bringUp(
	host: Host,
	signaling: Pick<SignalingAuthority, "candidate" | "onCandidate">,
	exchange: bigint,
	target: SignalingTarget,
	options: PeerOptions,
	signal: AbortSignal | undefined,
	label: string,
	negotiation: Negotiation,
): Promise<Session> {
	const bringup = new AbortController();
	let abortReason: unknown;
	const abort = (reason: unknown, useDefault = false): void => {
		if (bringup.signal.aborted) return;
		// `abortable` recognizes this Error. Retain the original reason for
		// callers that abort with an arbitrary thrown value.
		const cancelled = new GlowcapError(CLOSED, "WebRTC exchange cancelled");
		abortReason = useDefault ? cancelled : reason;
		bringup.abort(cancelled);
	};
	const forwardAbort = (): void => {
		const reason = signal?.reason;
		abort(reason, isDefaultAbort(reason));
	};
	const checkLive = (): void => {
		if (bringup.signal.aborted) throw abortReason;
	};
	const retainFailure = (primary: unknown, error: unknown, operation: string): void => {
		if (Object.is(error, primary)) return;
		if (typeof primary === "object" && primary != null) retainSecondaryFailure(primary, error);
		else host.recordCallerlessBindingFailure(operation, error);
	};
	const reportLate = (operation: string, error: unknown): void => {
		if (bringup.signal.aborted && (Object.is(error, abortReason) || error === bringup.signal.reason)) return;
		host.recordCallerlessBindingFailure(operation, error);
	};
	let peer: RtcPeer | null = null;
	let receivingCandidates = false;
	let disposeCandidates: (() => void) | null = null;
	const stopCandidates = (): void => {
		receivingCandidates = false;
		const dispose = disposeCandidates;
		disposeCandidates = null;
		if (dispose == null) return;
		try {
			// TypeScript lets a void callback return a promise. It may wait on
			// the listener closing, which itself joins this exchange.
			const result: unknown = dispose();
			if (result != null) {
				void Promise.resolve(result).catch((error) =>
					reportLate("webrtc.candidates.dispose.late-settlement", error)
				);
			}
		} catch (error) {
			if (!bringup.signal.aborted) abort(error);
			else reportLate("webrtc.candidates.dispose", error);
		}
	};
	// A channel can open before signaling acknowledges the answer or the
	// last candidate. Observe those sends without holding up the handshake.
	let handedOut = false;
	const sends = new SignalingSendOwner(label, (error) => {
		if (handedOut) host.recordCallerlessBindingFailure("webrtc.signaling.late-settlement", error);
		else if (bringup.signal.aborted) reportLate("webrtc.signaling.cancel.late-settlement", error);
		else abort(error);
	});
	const closePeer = (): void => {
		const closing = peer;
		peer = null;
		if (closing == null) return;
		try {
			closing.close(bringup.signal.reason);
		} catch (error) {
			host.recordCallerlessBindingFailure("webrtc.peer.close", error);
		}
	};
	const cancel = (): void => {
		sends.stopAdmission();
		closePeer();
		stopCandidates();
	};
	bringup.signal.addEventListener("abort", cancel, { once: true });
	if (signal?.aborted) forwardAbort();
	else signal?.addEventListener("abort", forwardAbort, { once: true });
	const run = async <T>(work: () => T | Promise<T>, onLateFailure: (error: unknown) => void): Promise<T> => {
		checkLive();
		return await abortable(Promise.resolve(work()), bringup.signal, onLateFailure);
	};
	const step = <T>(work: () => T | Promise<T>, name: string): Promise<T> =>
		run(work, (error) => reportLate(`webrtc.${name}.cancel.late-settlement`, error));
	try {
		checkLive();
		const source = options.iceServers;
		const iceServers = typeof source === "function"
			? await run(() => source.call(options, signal), (error) => {
				if (!signal?.aborted || !Object.is(error, signal.reason)) {
					host.recordCallerlessBindingFailure("webrtc.ice-servers.cancel.late-settlement", error);
				}
			})
			: source;
		checkLive();
		const connection = new RtcPeer({ offerer: negotiation.offerer, iceServers });
		peer = connection;
		checkLive();
		receivingCandidates = true;
		disposeCandidates = signaling.onCandidate(exchange, target, (ice) => {
			if (!receivingCandidates) return;
			void acceptRemoteCandidate(connection, ice).catch((error) => {
				if (peer != null && !bringup.signal.aborted) abort(error);
				else reportLate("webrtc.remote-candidate.late-settlement", error);
			});
		});
		checkLive();
		connection.onLocalCandidate((candidate) =>
			sends.admit(() => signaling.candidate(exchange, JSON.stringify(candidate)))
		);
		checkLive();
		await negotiation.negotiate(connection, step, sends);
		await step(() => connection.waitOpen(), "open");
		checkLive();
		negotiation.opened?.();
		checkLive();
		// The peer closes immediately on abort. An issued CapTP handshake
		// owns its adopted transport until it returns or completes rollback.
		let session: Session;
		try {
			session = await negotiation.establish(connection.channel());
		} catch (error) {
			if (!bringup.signal.aborted) throw error;
			// EOF is the ordinary consequence of closing the transport. Keep
			// a closure carrying a rollback failure, or any other failure.
			if (!isCleanChannelClose(error)) {
				retainFailure(abortReason, error, "webrtc.session.cancel.handshake");
			}
			throw abortReason;
		}
		try {
			sends.stopAdmission();
			stopCandidates();
			checkLive();
			peer = null;
			handedOut = true;
			return session;
		} catch (error) {
			abort(error);
			try {
				await session.closeTransport();
			} catch (cleanup) {
				retainFailure(abortReason, cleanup, "webrtc.session.cancel.cleanup");
			}
			throw error;
		}
	} catch (error) {
		if (!bringup.signal.aborted) abort(error);
		else if (error !== bringup.signal.reason) retainFailure(abortReason, error, "webrtc.exchange.cancel");
		closePeer();
		throw abortReason;
	} finally {
		// An abort can occur inside candidate registration before the
		// registration has returned its disposer.
		stopCandidates();
		bringup.signal.removeEventListener("abort", cancel);
		signal?.removeEventListener("abort", forwardAbort);
	}
}
