// The limits an embedder sets on a Host: the bounds its new sessions start
// with, its inbound queue, and the memory it may hold. `application.ts` owns
// what a Host does with its partners.

import { INVALID_ARGUMENT, SESSION_LIMIT_OPTIONS_ABI_VERSION } from "@glowcap/abi";
import { checkHost, GlowcapError } from "../errors.ts";
import { hostS } from "../internal/ffi/host.ts";
import { L } from "../internal/layout.ts";
import { HostLifecycle } from "./lifecycle.ts";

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

/** The bytes that `percent` hundredths of this machine's memory is. On Linux a
 * control group limit smaller than the machine counts in its place, so a
 * container reads its own limit. Pass the result to `Host.setMemoryLimit`
 * once, when the Host starts. A store's record cache and what the application
 * allocates are outside a Host's count, so choose a share that leaves them
 * room. A browser does not say how much memory it allows, so the call throws
 * there. */
export function machineMemoryShare(percent: number): number {
	if (!Number.isInteger(percent) || percent < 1 || percent > 100) {
		throw new GlowcapError(INVALID_ARGUMENT, "a memory share is a whole number from 1 to 100");
	}
	const out = new Uint8Array(8);
	checkHost(hostS.glowcap_host_machine_memory_share(percent, out));
	return Number(new DataView(out.buffer).getBigUint64(0, true));
}

/** Where a Host stands against its memory limit (`Host.memoryStanding`). */
export interface MemoryStanding {
	/** The Host holds calls that start new work and refuses new sessions. */
	refusing: boolean;
	/** Sessions that wait for memory now, with input to read or output to send. */
	sessionsHeld: number;
	/** Sessions refused as they opened, since the Host began. */
	sessionsRefused: bigint;
	/** Sessions ended to give memory back, since the Host began. */
	sessionsEnded: bigint;
}

export abstract class HostLimits extends HostLifecycle {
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
	 * sends until there is room, and still reads the releases and answers ahead
	 * of one. A limit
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
	 * Zero is refused. A change applies to input that already waits. */
	setMemoryPatience(patienceMs: number): void {
		if (!Number.isInteger(patienceMs) || patienceMs <= 0 || patienceMs > 0xffff_ffff) {
			throw new GlowcapError(
				INVALID_ARGUMENT,
				"memory patience is a positive whole number of milliseconds that fits 32 bits",
			);
		}
		checkHost(hostS.glowcap_host_set_memory_patience(this._raw, patienceMs));
	}

	/** Set how many bytes a session may hold and still have its new calls read
	 * while the Host refuses new work for memory. Such a call is read when it
	 * and a reply as large as a frame fit below the room the Host keeps for
	 * work that frees memory, so one session that fills the Host does not make
	 * a quiet one wait. Input a session has waiting does not count. The
	 * default of zero gives no session that room. */
	setMemorySessionFloor(floorBytes: number): void {
		if (!Number.isInteger(floorBytes) || floorBytes < 0 || floorBytes > 0xffff_ffff) {
			throw new GlowcapError(
				INVALID_ARGUMENT,
				"a session floor is a whole number of bytes that fits 32 bits",
			);
		}
		checkHost(hostS.glowcap_host_set_memory_session_floor(this._raw, floorBytes));
		// A higher floor is progress for input the Host held, and no caller waits on it.
		this.scheduleKick();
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

	/** The least limit `setMemoryLimit` takes now: what the Host has
	 * allocated, and no less than the room its largest frame needs. */
	leastMemoryLimit(): number {
		return Number(this._memory().getBigUint64(16, true));
	}

	/**
	 * Where this Host stands against its memory limit. glowcap logs none of
	 * it, so an application reads it to show or record.
	 */
	memoryStanding(): MemoryStanding {
		const out = new Uint8Array(24);
		checkHost(
			hostS.glowcap_host_memory_standing(
				this._raw,
				out.subarray(0, 4),
				out.subarray(4, 8),
				out.subarray(8, 16),
				out.subarray(16),
			),
		);
		const view = new DataView(out.buffer);
		return {
			refusing: view.getUint32(0, true) !== 0,
			sessionsHeld: view.getUint32(4, true),
			sessionsRefused: view.getBigUint64(8, true),
			sessionsEnded: view.getBigUint64(16, true),
		};
	}

	private _memory(): DataView {
		const out = new Uint8Array(24);
		checkHost(hostS.glowcap_host_memory(this._raw, out.subarray(0, 8), out.subarray(8, 16), out.subarray(16)));
		return new DataView(out.buffer);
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
