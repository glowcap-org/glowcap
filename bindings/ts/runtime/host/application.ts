// The CapTP host: multi-session CapTP product over the byte-fed host archive
// (libglowcap_host). Goblins' `mycapn` is two roles: the product maps
// to this `Host`, the router tables map to `engine.Node` that the host owns, and never
// a single-type equation. The `GlowcapHost` owns every decision: the retained
// identity, live-session directory, routing, transparent three-party
// redemption, and the gifter half's origination. What lives here is only what
// the embedder contract leaves to the binding: the host handle, the
// session-pointer → `Session` registry the action drain routes by, the vow table
// the drain's SETTLE/FAIL arms settle, the serialized action drain itself,
// gift-id entropy, and explicitly installed byte-channel connectors. The
// action decode+execute switch lives in `action.ts`; the pump lives in
// `pump.ts`; the dial executor lives in `dial.ts`. `session.ts` owns the
// `Session` they act on. `mod.ts` re-exports the public `Host`.

import { encodeWireText } from "../internal/wire_text.ts";
import {
	HOST_DURABLE_ENTROPY_LEN,
	HOST_DURABLE_SWISS_LEN,
	INVALID_ARGUMENT,
	NOT_FOUND,
	SESSION_LIMIT_OPTIONS_ABI_VERSION,
} from "@glowcap/abi";
import { refStruct } from "../abi_value.ts";
import { checkHost, type FetchFailed, GlowcapError } from "../errors.ts";
import { hostS } from "../internal/ffi/host.ts";
import { L } from "../internal/layout.ts";
import { NULL, type Ptr } from "../internal/ffi/runtime.ts";
import { selectorBuffer, selectorLength } from "../internal/selector.ts";
import { outPointer, outU64 } from "../internal/seam.ts";
import { type Locator, withOwnedLocator } from "../locator.ts";
import { finishFetch, withFarArgs } from "../promise.ts";
import type { Session } from "../session.ts";
import {
	type BehaviorEntry,
	currentTurnFor,
	type FfiBehaviorOwner,
	hostedFreePointer,
	registerBehavior,
	trampolinePointer,
	unregisterBehavior,
} from "../trampoline.ts";
import type { Connector } from "../transport.ts";
import { settled } from "../settled.ts";
import { type Argument, type Behavior, type CaptpVersion, captpVersionId, Ref } from "../value.ts";
import { hostGc } from "./state.ts";
import { HostLifecycle } from "./lifecycle.ts";

const utf8Decoder = new TextDecoder();

/** Selective overrides copied into sessions minted after the call. Omitted or
 * zero fields preserve the Host's current value. */
export interface SessionLimitOptions {
	readonly maxFrameBytes?: bigint | number;
	readonly queueCap?: bigint | number;
	readonly outboundHighWaterBytes?: bigint | number;
	readonly maxRetainedSentAnswerBytes?: bigint | number;
	/** Host-wide cap on live sessions. */
	readonly maxSessions?: bigint | number;
}

export abstract class HostApplication extends HostLifecycle implements FfiBehaviorOwner {
	installConnectors(connectors: readonly Connector[]): void {
		const pending = new Map<string, Connector>();
		for (const connector of connectors) {
			for (const transport of connector.transports) {
				if (transport.length === 0) {
					throw new GlowcapError(
						INVALID_ARGUMENT,
						"connector transport symbols must not be empty",
					);
				}
				const installed = pending.get(transport) ?? this._connectors.get(transport);
				if (installed != null && installed !== connector) {
					throw new GlowcapError(
						INVALID_ARGUMENT,
						`host already has a different connector for transport ${JSON.stringify(transport)}`,
					);
				}
				pending.set(transport, connector);
			}
		}
		for (const [transport, connector] of pending) {
			this._connectors.set(transport, connector);
		}
	}

	/** The explicitly installed byte-fed connector for `transport`, if any. */
	connectorFor(transport: string): Connector | null {
		return this._connectors.get(transport) ?? null;
	}

	/** Enliven a canonical persistent sturdyref without naming a session (ADR-0007): the
	 * Host selects an open session, joins a matching staged dial, or queues
	 * a DIAL action. An unmatched handshake or competing route plan reports
	 * would-block before allocating a vow. `Session.enliven` always uses that
	 * session and checks the peer. */
	async enliven(sturdyref: string, captpVersion?: CaptpVersion): Promise<Ref> {
		const raw = this.raw;
		const swiss = encodeWireText(sturdyref);
		const out = new Uint8Array(8);
		checkHost(
			captpVersion === undefined
				? hostS.glowcap_host_enliven(raw, swiss, BigInt(swiss.length), out)
				: hostS.glowcap_host_enliven_for_version(
					raw,
					captpVersionId(captpVersion),
					swiss,
					BigInt(swiss.length),
					out,
				),
		);
		return await this.#awaitHostCapability(new DataView(out.buffer).getBigUint64(0, true), "enliven");
	}

	/** Fetch a named publication at `locator`, selecting an existing session or
	 * asking the Host's Node to realize its concrete route. The Host's configured
	 * profile owns CapTP version, codec, and private route admission. */
	async fetchAt(locator: Locator, name: string): Promise<Ref> {
		const raw = this.raw;
		const encodedName = encodeWireText(name);
		const out = new Uint8Array(8);
		withOwnedLocator(locator, (owned) =>
			checkHost(
				hostS.glowcap_host_fetch_at(
					raw,
					owned.borrowView(),
					encodedName,
					BigInt(encodedName.length),
					out,
				),
			));
		return await this.#awaitHostCapability(new DataView(out.buffer).getBigUint64(0, true), "fetch");
	}

	async #awaitHostCapability(vow: bigint, operation: FetchFailed["operation"]): Promise<Ref> {
		this.vowMinted(vow);
		try {
			await this.kickActions();
			return finishFetch(await this.awaitVow(vow), operation, this);
		} finally {
			hostGc(this).parkVow(vow);
		}
	}

	/** Retain and select this Host's complete acceptable location. Later
	 * sessions advertise it regardless of their transport; existing sessions
	 * retain the locator their hello signed. */
	setAdvertisedLocator(locator: Locator): void {
		withOwnedLocator(
			locator,
			(owned) => checkHost(hostS.glowcap_host_set_advertised_locator(this._raw, owned.borrowView())),
		);
	}

	/** Remove this Host's retained locator for `transport`. */
	removeAdvertisedLocator(transport: string): void {
		const bytes = encodeWireText(transport);
		checkHost(hostS.glowcap_host_remove_advertised_locator(
			this._raw,
			bytes,
			BigInt(bytes.length),
		));
	}

	/** Apply selective limits to peers minted after this call. The durable
	 * sent-answer budget is separate from transient outbound flow pressure. */
	setSessionLimits(options: SessionLimitOptions = {}): void {
		const maxFrameBytes = sessionLimit("maxFrameBytes", options.maxFrameBytes);
		const queueCap = sessionLimit("queueCap", options.queueCap);
		const outboundHighWaterBytes = sessionLimit(
			"outboundHighWaterBytes",
			options.outboundHighWaterBytes,
		);
		const maxRetainedSentAnswerBytes = sessionLimit(
			"maxRetainedSentAnswerBytes",
			options.maxRetainedSentAnswerBytes,
			0xffff_ffffn,
		);
		const maxSessions = sessionLimit("maxSessions", options.maxSessions);
		const raw = new Uint8Array(L.SESSION_LIMIT_OPTIONS_SIZE);
		const view = new DataView(raw.buffer);
		view.setUint32(
			L.SESSION_LIMIT_OPTIONS_ABI_VERSION_OFF,
			SESSION_LIMIT_OPTIONS_ABI_VERSION,
			true,
		);
		L.setUsize(view, L.SESSION_LIMIT_OPTIONS_STRUCT_SIZE_OFF, raw.length);
		L.setUsize(view, L.SESSION_LIMIT_OPTIONS_MAX_FRAME_BYTES_OFF, maxFrameBytes);
		L.setUsize(view, L.SESSION_LIMIT_OPTIONS_QUEUE_CAP_OFF, queueCap);
		L.setUsize(
			view,
			L.SESSION_LIMIT_OPTIONS_OUTBOUND_HIGH_WATER_BYTES_OFF,
			outboundHighWaterBytes,
		);
		L.setUsize(
			view,
			L.SESSION_LIMIT_OPTIONS_MAX_RETAINED_SENT_ANSWER_BYTES_OFF,
			maxRetainedSentAnswerBytes,
		);
		L.setUsize(view, L.SESSION_LIMIT_OPTIONS_MAX_SESSIONS_OFF, maxSessions);
		checkHost(hostS.glowcap_host_set_session_limits(
			this._raw,
			raw,
		));
	}

	/** Configure queue bounds before any session or eventual send. Byte bounds
	 * include message spines and queue rows. No payload storage is allocated. */
	setIngressLimits(options: { maxPendingTurns: number; maxPendingBytes: number; maxChunkBytes: number }): void {
		const values = [options.maxPendingTurns, options.maxPendingBytes, options.maxChunkBytes];
		if (values.some((value) => !Number.isInteger(value) || value <= 0 || value > 0xffff_ffff)) {
			throw new GlowcapError(INVALID_ARGUMENT, "ingress limits must be positive uint32 integers");
		}
		checkHost(hostS.glowcap_host_set_ingress_limits(this._raw, values[0], values[1], values[2]));
	}

	/** Limit the memory this Host allocates to `limitBytes`, or remove the
	 * limit with `null`. Near its limit the Host holds each call a partner
	 * sends until there is room, and still reads releases and answers. A limit
	 * too small for the room the Host keeps to free memory is refused, and so
	 * is one below what the Host holds now. When a partner's input stays
	 * refused, the Host ends the session that holds the most memory. */
	setMemoryLimit(limitBytes: number | null): void {
		if (limitBytes != null && (!Number.isSafeInteger(limitBytes) || limitBytes <= 0)) {
			throw new GlowcapError(INVALID_ARGUMENT, "a memory limit is a positive safe integer, or null for none");
		}
		checkHost(hostS.glowcap_host_set_memory_limit(this._raw, BigInt(limitBytes ?? 0)));
		// Room is progress for input the Host held, and no caller waits on it.
		this.scheduleKick();
	}

	/** Set how long a partner's input may stay refused for memory before the
	 * Host ends the session that holds the most, in milliseconds. The default
	 * is five seconds. A long wait keeps every session and serves calls late.
	 * A short one ends a session sooner, so the others are served sooner.
	 * Zero is refused. A shorter wait applies to input that already waits. */
	setMemoryPatience(patienceMs: number): void {
		if (!Number.isInteger(patienceMs) || patienceMs < 0 || patienceMs > 0xffff_ffff) {
			throw new GlowcapError(
				INVALID_ARGUMENT,
				"a memory patience is a whole number of milliseconds that fits 32 bits",
			);
		}
		checkHost(hostS.glowcap_host_set_memory_patience(this._raw, patienceMs));
	}

	/** The bytes this Host and its sessions hold now. */
	memoryAllocated(): number {
		return Number(this._memory().getBigUint64(0, true));
	}

	/** This Host's memory limit in bytes, or `null` when it has none. */
	memoryLimit(): number | null {
		const limit = this._memory().getBigUint64(8, true);
		return limit === 0n ? null : Number(limit);
	}

	private _memory(): DataView {
		const out = new Uint8Array(16);
		checkHost(hostS.glowcap_host_memory(this._raw, out.subarray(0, 8), out.subarray(8)));
		return new DataView(out.buffer);
	}

	/** The canonical key designator (64 lowercase hex digits) for this host's
	 * identity seed (what a keyed-tcp locator names as its designator,
	 * (ADR-0028)). */
	designator(): string {
		const out = new Uint8Array(64);
		checkHost(hostS.glowcap_host_designator_from_seed(
			this._seed,
			32n,
			out,
			BigInt(out.length),
		));
		return utf8Decoder.decode(out);
	}

	/** This host's name on a sealed transport (128 lowercase hex digits): what
	 * a noise-tcp or noise-relay locator names as its designator (ADR-0082).
	 * Its first 64 digits are `designator()`. Each call derives the host's
	 * ML-DSA-87 key again, so keep the result. */
	sealedDesignator(): string {
		const out = new Uint8Array(128);
		checkHost(hostS.glowcap_host_sealed_designator_from_seed(
			this._seed,
			32n,
			out,
			BigInt(out.length),
		));
		return utf8Decoder.decode(out);
	}

	/** Host `behavior` once and bind `name` as a Host-wide alias. Fetch lazily
	 * projects the actor onto a session; a deposited gift keeps that exact actor
	 * when a recipient withdraws over its own exporter session (ADR-0039).
	 * Returns nothing; the gift's `Ref` is what the gifter passes on. */
	publish(name: string, behavior: Behavior): void {
		// A Host publication is bound to no single session: its forwards always go
		// through the host, and a turn it runs belongs to whichever session
		// the deliver arrived on.
		const bytes = encodeWireText(name);
		const ctx = this.registerHostedBehavior({ run: behavior, host: this, resolveLocal: null });
		try {
			checkHost(hostS.glowcap_host_publish(
				this._raw,
				bytes,
				BigInt(bytes.length),
				trampolinePointer(),
				ctx,
				hostedFreePointer(),
			));
		} catch (err) {
			this.unregisterHostedBehavior(ctx);
			throw err;
		}
		this.scheduleKick();
	}

	/** Publish `behavior` under a freshly minted durable swiss name and return
	 * that name (the swiss to place in a sturdyref beside this host's own
	 * locator, ADR-0007). Unpredictable, never reassigned, structurally
	 * disjoint from every mutable alias, removable only through
	 * {@link removeDurable}. When supplied, `entropy` lets an embedder retain
	 * and reproduce the same durable name; otherwise this method draws it. */
	publishDurable(behavior: Behavior, entropy?: Uint8Array): string {
		const entropyBytes = entropy == null
			? crypto.getRandomValues(new Uint8Array(HOST_DURABLE_ENTROPY_LEN))
			: new Uint8Array(entropy);
		if (entropyBytes.length !== HOST_DURABLE_ENTROPY_LEN) {
			throw new GlowcapError(
				INVALID_ARGUMENT,
				`durable entropy must be exactly ${HOST_DURABLE_ENTROPY_LEN} bytes`,
			);
		}
		const ctx = this.registerHostedBehavior({ run: behavior, host: this, resolveLocal: null });
		const swiss = new Uint8Array(HOST_DURABLE_SWISS_LEN);
		let written: number;
		try {
			written = hostS.glowcap_host_publish_durable(
				this._raw,
				entropyBytes,
				BigInt(entropyBytes.length),
				trampolinePointer(),
				ctx,
				hostedFreePointer(),
				swiss,
				BigInt(swiss.length),
			);
			if (written <= 0) checkHost(written);
		} catch (err) {
			this.unregisterHostedBehavior(ctx);
			throw err;
		}
		const name = utf8Decoder.decode(swiss.subarray(0, written));
		this.scheduleKick();
		return name;
	}

	/** Host `behavior` with no session, alias, or wire export and return an
	 * owned reference to it. The actor is collected, and its behavior entry
	 * released, once `release` or GC spends that reference and every exported
	 * copy is gone. Sending the reference over any session exports it there.
	 * Inside a behavior callback the spawn joins that turn. A refused spawn
	 * throws `GlowcapError` and hosts nothing. */
	spawn(behavior: Behavior): Ref {
		const turn = currentTurnFor(this);
		const raw = turn === null ? this.raw : NULL;
		const ctx = this.registerHostedBehavior({ run: behavior, host: this, resolveLocal: null });
		const out = new Uint8Array(8);
		try {
			checkHost(
				turn === null
					? hostS.glowcap_host_spawn(raw, trampolinePointer(), ctx, hostedFreePointer(), out)
					: hostS.glowcap_host_turn_spawn(turn, trampolinePointer(), ctx, hostedFreePointer(), out),
			);
		} catch (err) {
			this.unregisterHostedBehavior(ctx);
			throw err;
		}
		return hostGc(this).adoptRef(outU64(out));
	}

	/** Eventual-send `verb(args)` to `target` at its actual home, local or
	 * far, without naming a session. `target` is a reference this Host holds.
	 * Pipeline through `Session.send` to address a `RemotePromise`. The promise
	 * settles with the answer, and the answer's vow is released when it
	 * settles. The Host queue owns admitted work, so abandoning the promise
	 * does not cancel it. A refused send queues nothing and rejects with the
	 * refusal. Inside a behavior callback the send commits with that turn. */
	async send(target: Ref, verb: string | null, args: Argument[] = []): Promise<Argument> {
		const turn = currentTurnFor(this);
		const raw = this.raw;
		const verbBytes = selectorBuffer(verb);
		const out = new Uint8Array(8);
		withFarArgs({ hostRaw: raw, hostOwner: this }, args, (argsBuf) =>
			checkHost(
				turn === null
					? hostS.glowcap_host_send(
						raw,
						refStruct(target),
						verbBytes,
						selectorLength(verbBytes),
						argsBuf,
						BigInt(args.length),
						out,
					)
					: hostS.glowcap_host_turn_send(
						turn,
						refStruct(target),
						verbBytes,
						selectorLength(verbBytes),
						argsBuf,
						BigInt(args.length),
						out,
					),
			));
		const vow = outU64(out);
		this.vowMinted(vow, true);
		try {
			await this.kickActions();
			return await this.awaitVow(vow);
		} finally {
			hostGc(this).parkVow(vow);
		}
	}

	/** Queue a notification to `target` at its actual home with no reply.
	 * `target` is a reference this Host holds. This returns once the
	 * notification is queued, where `Session.tell` is awaited. A refusal
	 * throws `GlowcapError` and queues nothing. Inside a behavior callback the
	 * notification commits with that turn. */
	tell(target: Ref, verb: string | null, args: Argument[] = []): void {
		const turn = currentTurnFor(this);
		const raw = this.raw;
		const verbBytes = selectorBuffer(verb);
		withFarArgs({ hostRaw: raw, hostOwner: this }, args, (argsBuf) =>
			checkHost(
				turn === null
					? hostS.glowcap_host_tell(
						raw,
						refStruct(target),
						verbBytes,
						selectorLength(verbBytes),
						argsBuf,
						BigInt(args.length),
					)
					: hostS.glowcap_host_turn_tell(
						turn,
						refStruct(target),
						verbBytes,
						selectorLength(verbBytes),
						argsBuf,
						BigInt(args.length),
					),
			));
		this.scheduleKick();
	}

	/** Retain one callback entry for this Host's FFI lifetime. */
	registerHostedBehavior(entry: BehaviorEntry): bigint {
		const ctx = registerBehavior(entry, this);
		this._behaviorEntries.set(ctx, entry);
		this._finalizerState.behaviorIds.add(ctx);
		return ctx;
	}

	/** FFI `HostedActor.free`: forget the JS owner exactly when its actor's
	 * final alias/export/gift root is gone. */
	ffiBehaviorReleased(ctx: bigint): void {
		const hostedId = this._behaviorEntries.get(ctx)?.hostedId;
		if (hostedId !== undefined && this.hosted.get(hostedId) === ctx) this.hosted.delete(hostedId);
		this._behaviorEntries.delete(ctx);
		this._finalizerState.behaviorIds.delete(ctx);
	}

	/** Undo a refused callback mint before it joins Host authority. */
	unregisterHostedBehavior(ctx: bigint): void {
		this._behaviorEntries.delete(ctx);
		this._finalizerState.behaviorIds.delete(ctx);
		unregisterBehavior(ctx);
	}

	/** Publish exact held authority. The name owns its own root until removal;
	 * after removal, the same entropy restores the name; live collisions refuse. */
	publishReference(reference: Ref, entropy?: Uint8Array): string {
		const seed = entropy ?? crypto.getRandomValues(new Uint8Array(HOST_DURABLE_ENTROPY_LEN));
		if (seed.length !== HOST_DURABLE_ENTROPY_LEN) {
			throw new GlowcapError(INVALID_ARGUMENT, "invalid durable entropy length");
		}
		const out = new Uint8Array(HOST_DURABLE_SWISS_LEN);
		const written = hostS.glowcap_host_publish_reference(
			this._raw,
			refStruct(reference),
			seed,
			BigInt(seed.length),
			out,
			BigInt(out.length),
		);
		if (written <= 0) checkHost(written);
		if (written !== out.length) throw new Error("publication returned an invalid name length");
		this.scheduleKick();
		return utf8Decoder.decode(out);
	}

	/** Remove a minted durable publication (ADR-0007): the old sturdyref
	 * misses from now on, while issued `Ref`s and deposited gifts keep the
	 * exact actor. Returns false when no such durable name exists. */
	removeDurable(swiss: string): boolean {
		const bytes = encodeWireText(swiss);
		const rc = hostS.glowcap_host_remove_durable(this._raw, bytes, BigInt(bytes.length));
		if (rc === NOT_FOUND) return false;
		checkHost(rc);
		this.scheduleKick();
		return true;
	}

	/** Remove the Host-wide alias `name` (alias-only): a later fetch misses on
	 * every session, while issued `Ref`s and deposited gifts keep the exact
	 * actor. Its JS behavior is released with that actor's final FFI root.
	 * Returns false when no such alias exists. */
	unpublish(name: string): boolean {
		const bytes = encodeWireText(name);
		const rc = hostS.glowcap_host_unpublish(this._raw, bytes, BigInt(bytes.length));
		if (rc === NOT_FOUND) return false;
		checkHost(rc);
		this.scheduleKick();
		return true;
	}

	/** Track a live session by its session address. Binding-internal: the
	 * `Session` constructor calls it. */
	registerSession(ptr: Ptr, session: Session): void {
		this._sessions.set(ptr, session);
	}

	/** Keep a session's running writer under Host release. Binding-internal:
	 * the writer registers when its first FLUSH or CLOSE starts it. */
	trackSessionWriter(writer: Promise<void>): void {
		this._sessionWriters.add(writer);
		const retire = () => {
			this._sessionWriters.delete(writer);
		};
		void writer.then(retire, (error) => {
			retire();
			this.recordCallerlessBindingFailure("host.action", error);
		});
	}

	/** Retain one physical channel-close barrier independently of the FFI
	 * Session address. Binding-internal: Session registers exactly once when it
	 * creates the close promise. */
	trackSessionRetirement(retirement: Promise<void>): void {
		// A standalone Session close has its own caller and remains authoritative.
		// Host/loop teardown starts by setting this latch; only then does the Host
		// become the surviving owner that must join an unregistered session.
		if (!this._releaseStarted) return;
		this._sessionRetirements.add(retirement);
		// The host close barrier joins `_sessionRetirements` and claims the result.
		void settled(retirement);
	}

	/** Give a session's failed ending to the Host close that is waiting for it.
	 * A session that ends while its Host stays open reports to its own callers.
	 * Binding-internal. */
	recordRetirementFailure(failure: unknown): void {
		if (this._releaseStarted) this.trackSessionRetirement(Promise.reject(failure));
	}

	/** Stop tracking this released wrapper. FFI addresses may be recycled;
	 * stale teardown must never delete a newer Session registered at the same
	 * address. The operation is identity over the exact registered instance,
	 * so any object reference names it. Binding-internal. */
	unregisterSession(ptr: Ptr, session: object): void {
		if (this._sessions.get(ptr) === session) this._sessions.delete(ptr);
	}

	/** Look up a live session by its session address. Binding-internal: the
	 * action drain's FLUSH/CLOSE arms route through it. */
	getSession(ptr: Ptr): Session | undefined {
		return this._sessions.get(ptr);
	}

	/** Project the ingress session a callback turn names onto its public wrapper.
	 * A driver may have opened the session without an application-facing shell,
	 * so loop-owned sessions are adopted lazily. A turn the application itself
	 * originated names no session. Binding-internal. */
	turnSession(ptr: Ptr): Session | null {
		if (ptr === NULL) return null;
		const existing = this._sessions.get(ptr);
		if (existing !== undefined) return existing;
		return this._driverLoop?.adoptSession(ptr) ?? null;
	}

	/** The live `Session` homing remote `ref`, or null for a local, stale,
	 * foreign-Host, or closed-session capability. Deterministic (ADR-0034): the reply's
	 * own token carries its route, so `Session.sendRedeeming` resolves the exact
	 * exporter session it should host its back-channel on (no capture window,
	 * no dependence on which dial completed first), and it finds an exporter that
	 * a prior redeem already dialed (a cache hit that mints no new dial at all).
	 * `Session.sendRedeeming` suppresses its own sending session and surfaces
	 * only a different exporter. Binding-internal. */
	exporterFor(ref: Ref): Session | null {
		const refBuf = refStruct(ref);
		let ptr: Ptr;
		if (this._driverLoop != null) {
			ptr = this._driverLoop.claimReferenceExporter(refBuf) ?? NULL;
		} else {
			const out = new Uint8Array(8);
			checkHost(hostS.glowcap_host_reference_exporter(this._raw, refBuf, out));
			ptr = outPointer(out);
		}
		if (ptr === NULL) return null;
		const found = this._sessions.get(ptr) ?? null;
		if (found == null && this._driverLoop != null) {
			// A loop-owned Host redeems inside its own steps (ADR-0024), so the
			// exporter session it dialed exists with no wrapper yet. Wrap it
			// lazily. Adoption registers it, so a repeat lookup returns this
			// same object and the loop stays its release authority.
			return this._driverLoop.adoptSession(ptr);
		}
		return found;
	}
}

function sessionLimit(name: string, value: bigint | number | undefined, ceiling?: bigint): bigint {
	if (value === undefined) return 0n;
	if (typeof value === "number" && (!Number.isSafeInteger(value) || value < 0)) {
		throw new GlowcapError(INVALID_ARGUMENT, `${name} must be a non-negative safe integer or bigint`);
	}
	const exact = BigInt(value);
	const max = ceiling ?? (L.ptrSize === 4 ? 0xffff_ffffn : 0xffff_ffff_ffff_ffffn);
	if (exact < 0n || exact > max) {
		throw new GlowcapError(INVALID_ARGUMENT, `${name} exceeds this target's supported range`);
	}
	return exact;
}
