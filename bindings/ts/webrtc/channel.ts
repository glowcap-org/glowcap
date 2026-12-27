/**
 * Adapt a browser RTCDataChannel into a glowcap packet channel.
 * Each read or write carries one binary DataChannel message. The adapter
 * bounds queued packets and waits for outgoing buffer space. The Host
 * handles CapTP encoding and protocol decisions.
 *
 * @module
 */

import type { Channel } from "@glowcap/runtime";
import {
	BINDING_BROWSER_CHANNEL_MAX_QUEUED_MESSAGES,
	TRANSPORT_WEBRTC_MAX_PACKET_BYTES,
	WEBRTC_DATA_CHANNEL_QUEUE_BYTES,
} from "@glowcap/abi";

// An RTCDataChannel exposes `bufferedAmount` and a `bufferedamountlow` event, so
// `write` gates outbound flow without timer polling: hold the next write until
// the send buffer drains below the high-water, so a fast producer is
// backpressured rather than growing memory. SCTP's own flow control backs this.
const rtcSendHighWaterBytes = WEBRTC_DATA_CHANNEL_QUEUE_BYTES;
const rtcReceiveMaxQueuedBytes = WEBRTC_DATA_CHANNEL_QUEUE_BYTES;

type PendingRead = {
	resolve(value: Uint8Array | null): void;
	reject(error: unknown): void;
};

// RTCDataChannel.send accepts an ArrayBuffer view, never shared memory.
function sendable(data: Uint8Array): data is Uint8Array<ArrayBuffer> {
	return data.buffer instanceof ArrayBuffer;
}

function binaryPacket(data: unknown): Uint8Array | null {
	if (data instanceof ArrayBuffer) return new Uint8Array(data);
	if (ArrayBuffer.isView(data)) return new Uint8Array(data.buffer, data.byteOffset, data.byteLength);
	return null;
}

/** Adapt an ordered, reliable `dc` to a `Channel`. Inbound packets are bounded
 * until the runtime claims them; outbound writes resolve once `bufferedAmount`
 * is at or below the high-water, so a fast producer is backpressured rather
 * than growing memory. Closing the channel runs `release` after closing `dc`,
 * so the owner of the connection beneath it retires that too. A close given a
 * failure ends the reads with it, after the packets already received. */
export function rtcChannel(
	dc: RTCDataChannel,
	release: () => void = () => {},
): Channel & { close(failure?: Error | null): void } {
	dc.binaryType = "arraybuffer";
	dc.bufferedAmountLowThreshold = rtcSendHighWaterBytes;
	const queue: Uint8Array[] = [];
	let queuedBytes = 0;
	let pending: PendingRead | null = null;
	let writing: Promise<void> = Promise.resolve();
	let pendingWriteBytes = 0;
	let pendingWrites = 0;
	let pendingDrain: ((error: Error | null) => void) | null = null;
	let released = false;
	// Undefined while open, null at EOF, or the channel's terminal failure.
	let closedWith: Error | null | undefined;

	function waitForDrain(): Promise<void> {
		if (closedWith !== undefined || dc.readyState !== "open") {
			return Promise.reject(closedWith ?? new Error("webrtc: data channel closed"));
		}
		if (dc.bufferedAmount <= rtcSendHighWaterBytes) return Promise.resolve();
		// Writes are serialized, so only the active write can wait for drain.
		return new Promise((resolve, reject) => {
			const settle = (error: Error | null) => {
				if (pendingDrain !== settle) return;
				pendingDrain = null;
				dc.removeEventListener("bufferedamountlow", onDrain);
				if (error) reject(error);
				else resolve();
			};
			const onDrain = () => settle(dc.readyState === "open" ? null : new Error("webrtc: data channel closed"));
			pendingDrain = settle;
			dc.addEventListener("bufferedamountlow", onDrain);
			// The buffer or channel state can change before the listener is installed.
			if (dc.bufferedAmount <= rtcSendHighWaterBytes || dc.readyState !== "open") onDrain();
		});
	}

	function finish(error: Error | null): void {
		if (closedWith !== undefined) return;
		closedWith = error;
		const waiter = pending;
		pending = null;
		if (error) waiter?.reject(error);
		else waiter?.resolve(null);
		pendingDrain?.(error ?? new Error("webrtc: data channel closed"));
		if (error) dc.close();
	}

	dc.onmessage = (event: MessageEvent) => {
		if (closedWith !== undefined) return;
		const packet = binaryPacket(event.data);
		if (packet == null) {
			finish(new Error("webrtc: expected binary data channel message"));
			return;
		}
		if (packet.byteLength > TRANSPORT_WEBRTC_MAX_PACKET_BYTES) {
			finish(new Error("webrtc: packet exceeds transport cap"));
			return;
		}
		if (
			queue.length >= BINDING_BROWSER_CHANNEL_MAX_QUEUED_MESSAGES ||
			queuedBytes + packet.byteLength > rtcReceiveMaxQueuedBytes
		) {
			finish(new Error("webrtc: inbound packet queue overflow"));
			return;
		}
		const waiter = pending;
		if (waiter) {
			pending = null;
			waiter.resolve(packet);
			return;
		}
		queue.push(packet);
		queuedBytes += packet.byteLength;
	};
	dc.onclose = () => finish(null);
	dc.onerror = () => finish(new Error("webrtc: data channel error"));

	return {
		read(): Promise<Uint8Array | null> {
			const packet = queue.shift();
			if (packet) {
				queuedBytes -= packet.byteLength;
				return Promise.resolve(packet);
			}
			if (closedWith != null) return Promise.reject(closedWith);
			if (closedWith === null) return Promise.resolve(null);
			if (pending) return Promise.reject(new Error("webrtc: concurrent reads are not supported"));
			return new Promise<Uint8Array | null>((resolve, reject) => {
				pending = { resolve, reject };
			});
		},
		async write(data: Uint8Array): Promise<void> {
			if (!sendable(data)) throw new TypeError("webrtc: packet requires an ArrayBuffer");
			const bytes = data.byteLength;
			if (bytes > TRANSPORT_WEBRTC_MAX_PACKET_BYTES) {
				throw new Error("webrtc: packet exceeds transport cap");
			}
			if (
				pendingWrites >= BINDING_BROWSER_CHANNEL_MAX_QUEUED_MESSAGES ||
				pendingWriteBytes + bytes > rtcSendHighWaterBytes
			) {
				throw new Error("webrtc: outbound queue exceeded");
			}
			pendingWrites++;
			pendingWriteBytes += bytes;
			const current = writing.then(async () => {
				if (closedWith !== undefined || dc.readyState !== "open") {
					throw closedWith ?? new Error("webrtc: data channel closed");
				}
				if (data.byteLength !== bytes) throw new TypeError("webrtc: write buffer changed size");
				dc.send(data);
				await waitForDrain();
			}).finally(() => {
				pendingWrites--;
				pendingWriteBytes -= bytes;
			});
			writing = current;
			await current;
		},
		close(failure: Error | null = null): void {
			if (released) return;
			released = true;
			dc.onmessage = null;
			dc.onclose = null;
			dc.onerror = null;
			finish(failure);
			try {
				dc.close();
			} finally {
				release();
			}
		},
	};
}
