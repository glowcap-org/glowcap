import { BINDING_BROWSER_CHANNEL_MAX_QUEUED_MESSAGES as queueLimit } from "@glowcap/abi";
import { takeRuntimeFailures } from "../context.ts";
import { secondaryFailures } from "../errors.ts";
import { openWebSocketChannel, webSocketChannel } from "../websocket.ts";
import { assertEquals, assertRejects } from "../../test/assert.ts";

function assertIncludes(actual: string, expected: string): void {
	if (!actual.includes(expected)) {
		throw new Error(`expected "${actual}" to include "${expected}"`);
	}
}

class FakeWebSocket {
	static readonly CONNECTING = 0;
	static readonly OPEN = 1;
	static readonly CLOSING = 2;
	static readonly CLOSED = 3;
	binaryType: BinaryType = "blob";
	readyState: number = WebSocket.OPEN;
	bufferedAmount: number = 0;
	onmessage: ((event: MessageEvent) => void) | null = null;
	onclose: ((event: CloseEvent) => void) | null = null;
	onerror: (() => void) | null = null;
	onopen: (() => void) | null = null;
	closeCode: number | undefined;
	closeReason: string | undefined;
	#listeners: Record<string, Array<() => void>> = {};
	sendBufferedAmount = 0;
	sendCount = 0;
	sentLengths: number[] = [];
	sent: Uint8Array[] = [];
	closeCalls = 0;
	autoClose = true;

	addEventListener(type: string, listener: () => void): void {
		(this.#listeners[type] ??= []).push(listener);
	}

	removeEventListener(type: string, listener: () => void): void {
		const listeners = this.#listeners[type];
		if (listeners == null) return;
		this.#listeners[type] = listeners.filter((item) => item !== listener);
	}

	#emit(type: string): void {
		for (const listener of this.#listeners[type] ?? []) listener();
	}

	send(data: Uint8Array): void {
		this.sendCount++;
		this.sentLengths.push(data.byteLength);
		this.sent.push(data);
		this.bufferedAmount = this.sendBufferedAmount;
	}

	close(code?: number, reason?: string): void {
		if (code !== undefined && code !== 1000 && (code < 3000 || code > 4999)) {
			throw new DOMException("invalid application close code", "InvalidAccessError");
		}
		this.closeCalls++;
		this.closeCode = code;
		this.closeReason = reason;
		if (this.autoClose) this.finishClose(true, code ?? 1000, reason ?? "");
	}

	finishClose(wasClean: boolean, code = 1000, reason = ""): void {
		this.readyState = WebSocket.CLOSED;
		this.onclose?.({ wasClean, code, reason } as CloseEvent);
		this.#emit("close");
	}

	error(): void {
		this.onerror?.();
		this.#emit("error");
	}

	message(bytes: number): void {
		this.onmessage?.({ data: new ArrayBuffer(bytes) } as MessageEvent);
	}

	text(value: string): void {
		this.onmessage?.({ data: value } as MessageEvent);
	}
}

const realWebSocket = globalThis.WebSocket;

Deno.test("webSocketChannel bounds unpausable browser inbound queue", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket, { inboundHighWaterBytes: 10 });

	ws.message(11);
	try {
		await channel.read();
	} catch (err) {
		assertIncludes(String(err), "WebSocket inbound queue exceeded");
		assertEquals(ws.closeCode, 4009);
		assertEquals(ws.closeReason, "inbound queue exceeded");
		return;
	}
	throw new Error("expected bounded inbound queue to reject the read");
});

Deno.test("webSocketChannel debits inbound queue after each read", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket, { inboundHighWaterBytes: 10 });

	ws.message(6);
	const first = await channel.read();
	assertEquals(first?.byteLength, 6);

	ws.message(5);
	const second = await channel.read();
	assertEquals(second?.byteLength, 5);
	assertEquals(ws.closeCode, undefined);
});

Deno.test("webSocketChannel releases message capacity as a reader drains the queue", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);
	for (let i = 0; i < queueLimit; i++) ws.message(1);
	assertEquals((await channel.read())?.byteLength, 1);
	ws.message(0);
	for (let i = 1; i < queueLimit; i++) await channel.read();
	assertEquals((await channel.read())?.byteLength, 0);
	assertEquals(ws.closeCalls, 0);
	for (let i = 0; i <= queueLimit; i++) ws.message(1);
	assertEquals(ws.closeCode, 4009);
	await channel.close();
});

Deno.test("webSocketChannel releases write slots after delivery", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const packet = new Uint8Array([1]);
	const writes = Array.from({ length: queueLimit }, () => channel.write(packet));
	const extra = await Promise.allSettled([channel.write(packet)]);
	assertEquals(extra[0].status, "rejected");
	await Promise.all(writes);
	await channel.write(packet);
	assertEquals(ws.sendCount, queueLimit + 1);
});

Deno.test("webSocketChannel does not confuse coalesced transport chunks with CapTP frames", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);

	ws.message(16 * 1024);
	const chunk = await channel.read();
	assertEquals(chunk?.byteLength, 16 * 1024);
	assertEquals(ws.closeCode, undefined);
});

Deno.test("webSocketChannel rejects text instead of reinterpreting it as CapTP bytes", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);

	ws.text("not binary");
	try {
		await channel.read();
	} catch (err) {
		assertIncludes(String(err), "text messages are not CapTP bytes");
		assertEquals(ws.closeCode, 4003);
		assertEquals(ws.closeReason, "binary messages required");
		return;
	}
	throw new Error("expected a text WebSocket message to reject the byte channel");
});

Deno.test("webSocketChannel rejects a throttled write when the socket closes", async () => {
	const ws = new FakeWebSocket();
	ws.sendBufferedAmount = 1 << 21;
	const channel = webSocketChannel(ws as unknown as WebSocket);

	const write = channel.write(new Uint8Array([1]));
	await Promise.resolve();
	assertEquals(ws.sendCount, 1);
	ws.close();
	try {
		await write;
	} catch (err) {
		assertIncludes(String(err), "WebSocket closed");
		return;
	}
	throw new Error("expected closed socket to reject the pending write");
});

Deno.test("webSocketChannel returns one joined close barrier to every lifecycle owner", async () => {
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const first = channel.close();
	const second = channel.close();
	assertEquals(first, second);
	assertEquals(ws.closeCalls, 1);
	let settled = false;
	void first.then(() => settled = true);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(settled, false);
	ws.finishClose(true);
	await first;
	assertEquals(settled, true);
});

Deno.test("webSocketChannel rejects an abnormal close through its shared barrier", async () => {
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const closed = channel.close();
	ws.finishClose(false, 1006, "connection lost");
	try {
		await closed;
	} catch (error) {
		assertIncludes(String(error), "closed abnormally (code 1006): connection lost");
		return;
	}
	throw new Error("expected abnormal close to reject the close barrier");
});

Deno.test("webSocketChannel keeps the peer's Close reason whether or not the teardown was clean", async () => {
	for (const wasClean of [true, false]) {
		const ws = new FakeWebSocket();
		ws.autoClose = false;
		const channel = webSocketChannel(ws as unknown as WebSocket);
		const closed = channel.close();
		ws.finishClose(wasClean, 1011, "Connection refused (os error 111)");
		let failure = "";
		await closed.catch((error) => failure = String(error));
		assertIncludes(failure, "closed by the peer (code 1011): Connection refused (os error 111)");
	}
});

Deno.test("webSocketChannel does not read the echo of its own Close as the peer's cause", async () => {
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const closed = channel.close(4001, "relay stopped");
	ws.finishClose(true, 4001, "relay stopped");
	await closed;
	const answered = new FakeWebSocket();
	answered.autoClose = false;
	const answering = webSocketChannel(answered as unknown as WebSocket);
	const closing = answering.close(4001, "relay stopped");
	answered.finishClose(true, 1011, "rendezvous peer is not registered");
	let failure = "";
	await closing.catch((error) => failure = String(error));
	assertIncludes(failure, "closed by the peer (code 1011): rendezvous peer is not registered");
});

Deno.test("webSocketChannel joins cancellation of an opening socket without reporting a failure", async () => {
	const ws = new FakeWebSocket();
	ws.readyState = WebSocket.CONNECTING;
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const closed = channel.close(1000, "rendezvous stopped");
	const completion = Promise.all([closed, channel.read()]);
	void completion.catch(() => {});
	let settled = false;
	void closed.then(() => settled = true, () => settled = true);
	ws.error();
	await Promise.resolve();
	assertEquals(settled, false);
	ws.finishClose(false, 1006);
	const [, value] = await completion;
	assertEquals(value, null);
	assertEquals(ws.closeCalls, 1);
});

Deno.test("webSocketChannel keeps an I/O error primary while joining physical close", async () => {
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const read = channel.read();
	ws.error();
	await read.catch((error) => assertIncludes(String(error), "WebSocket error"));
	const closed = channel.close();
	let settled = false;
	void closed.catch(() => settled = true);
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(settled, false);
	ws.finishClose(true);
	await closed.catch((error) => assertIncludes(String(error), "WebSocket error"));
	assertEquals(settled, true);
});

Deno.test("webSocketChannel delivers what arrived before a failure, then the failure", async () => {
	const failures: [(ws: FakeWebSocket) => void, string][] = [
		[(ws) => ws.finishClose(false, 1006, "connection lost"), "connection lost"],
		[(ws) => ws.error(), "WebSocket error"],
		[(ws) => ws.text("words"), "text messages"],
		[(ws) => ws.message(11), "inbound queue exceeded"],
	];
	for (const [fail, message] of failures) {
		const ws = new FakeWebSocket();
		const channel = webSocketChannel(ws as unknown as WebSocket, { inboundHighWaterBytes: 10 });
		ws.message(3);
		ws.message(2);
		fail(ws);
		assertEquals((await channel.read())?.byteLength, 3);
		assertEquals((await channel.read())?.byteLength, 2);
		for (let repeat = 0; repeat < 2; repeat++) await assertRejects(() => channel.read(), message);
	}
});

Deno.test("webSocketChannel returns a close refusal to its lifecycle owner", async () => {
	takeRuntimeFailures();
	const refusal = new Error("close refused");
	class RefusingWebSocket extends FakeWebSocket {
		override close(): void {
			throw refusal;
		}
	}
	const ws = new RefusingWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const read = assertRejects(() => channel.read());
	assertEquals(await assertRejects(() => channel.close()), refusal);
	assertEquals(await assertRejects(() => channel.write(new Uint8Array([1]))), refusal);
	assertEquals(ws.sendCount, 0);
	ws.error();
	assertEquals(await read, refusal);
	assertEquals(await assertRejects(() => channel.read()), refusal);
	assertEquals(takeRuntimeFailures().length, 1);
});

Deno.test("webSocketChannel preserves a non-Error close refusal", async () => {
	const refusal: unknown = null;
	class RefusingWebSocket extends FakeWebSocket {
		override close(): void {
			throw refusal;
		}
	}
	const channel = webSocketChannel(new RefusingWebSocket() as unknown as WebSocket);
	let observed: unknown = undefined;
	await channel.close().catch((error) => observed = error);
	assertEquals(observed, refusal);
});

Deno.test("webSocketChannel bounds a close whose event never arrives", async () => {
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	ws.readyState = WebSocket.CONNECTING;
	const channel = webSocketChannel(ws as unknown as WebSocket, { closeTimeoutMs: 5 });
	const read = assertRejects(() => channel.read());
	const write = () => channel.write(new Uint8Array([1]));
	const writers = Promise.all([assertRejects(write), assertRejects(write)]);
	await Promise.resolve();
	const timeout = await assertRejects(() => channel.close(), "close timed out after 5ms");
	assertEquals(await read, timeout);
	for (const error of await writers) assertIncludes(String(error), "WebSocket closed");
	assertEquals(ws.sendCount, 0);
});

Deno.test("webSocketChannel reports an abnormal close after its barrier timed out", async () => {
	takeRuntimeFailures();
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket, { closeTimeoutMs: 1 });
	await channel.close().catch(() => {});
	ws.finishClose(false, 1006, "late connection loss");
	const failures = takeRuntimeFailures();
	assertEquals(failures.length, 1);
	assertEquals(failures[0].operation, "websocket.close.late-settlement");
	assertIncludes(failures[0].primaryMessage, "late connection loss");
});

Deno.test("webSocketChannel serializes concurrent writers behind backpressure", async () => {
	const ws = new FakeWebSocket();
	ws.sendBufferedAmount = 1 << 21;
	const channel = webSocketChannel(ws as unknown as WebSocket);

	const first = channel.write(new Uint8Array([1]));
	const second = channel.write(new Uint8Array([2]));
	await new Promise((resolve) => setTimeout(resolve, 0));
	assertEquals(ws.sendCount, 1);
	ws.close();
	await Promise.allSettled([first, second]);
	assertEquals(ws.sendCount, 1);
});

Deno.test("webSocketChannel bounds the retained concurrent write backlog", async () => {
	const ws = new FakeWebSocket();
	ws.sendBufferedAmount = 1 << 21;
	const channel = webSocketChannel(ws as unknown as WebSocket);

	const admitted = channel.write(new Uint8Array(1 << 20));
	const refused = channel.write(new Uint8Array([2]));
	try {
		await refused;
	} catch (err) {
		assertIncludes(String(err), "WebSocket outbound queue exceeded");
		ws.close();
		await Promise.allSettled([admitted]);
		return;
	}
	throw new Error("expected the retained write backlog to be bounded");
});

Deno.test("webSocketChannel splits one oversized write into bounded transport chunks", async () => {
	const ws = new FakeWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const payload = new Uint8Array((1 << 20) + 7);

	await channel.write(payload);
	assertEquals(ws.sendCount, 2);
	assertEquals(ws.sentLengths[0], 1 << 20);
	assertEquals(ws.sentLengths[1], 7);
	assertEquals(ws.sent[0].buffer, payload.buffer);
	assertEquals(ws.sent[1].buffer, payload.buffer);
	assertEquals(ws.sent[1].byteOffset, 1 << 20);
});

Deno.test("webSocketChannel stops between chunks as soon as close is requested", async () => {
	const ws = new FakeWebSocket();
	ws.autoClose = false;
	const channel = webSocketChannel(ws as unknown as WebSocket);
	const write = assertRejects(() => channel.write(new Uint8Array((1 << 20) + 1)), "WebSocket closed");
	await Promise.resolve();
	assertEquals(ws.sendCount, 1);
	const closed = channel.close();
	await write;
	assertEquals(ws.sendCount, 1);
	ws.finishClose(true);
	await closed;
});

Deno.test("webSocketChannel observes an open transition during listener installation", async () => {
	class SilentlyOpeningWebSocket extends FakeWebSocket {
		constructor() {
			super();
			this.readyState = WebSocket.CONNECTING;
		}

		override addEventListener(type: string, listener: () => void): void {
			if (type === "open") this.readyState = WebSocket.OPEN;
			super.addEventListener(type, listener);
		}
	}
	const ws = new SilentlyOpeningWebSocket();
	const channel = webSocketChannel(ws as unknown as WebSocket);

	await channel.write(new Uint8Array([1]));
	assertEquals(ws.sendCount, 1);
});

Deno.test("openWebSocketChannel rejects invalid bounds before opening a socket", async () => {
	let constructed = 0;
	class CountingWebSocket extends FakeWebSocket {
		constructor(_url: string) {
			super();
			constructed++;
		}
	}
	try {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket =
			CountingWebSocket as unknown as typeof WebSocket;
		try {
			await openWebSocketChannel("ws://example.invalid", { inboundHighWaterBytes: 0 });
		} catch (err) {
			assertIncludes(String(err), "positive safe integer");
			assertEquals(constructed, 0);
			return;
		}
		throw new Error("expected invalid inbound bound to reject");
	} finally {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket = realWebSocket;
	}
});

Deno.test("openWebSocketChannel rejects when the socket closes before open", async () => {
	class ClosingWebSocket extends FakeWebSocket {
		constructor(_url: string) {
			super();
			queueMicrotask(() => this.close());
		}
	}
	try {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket =
			ClosingWebSocket as unknown as typeof WebSocket;
		const opened = openWebSocketChannel("ws://example.invalid");
		try {
			await opened;
		} catch (err) {
			assertIncludes(String(err), "closed before open");
			return;
		}
		throw new Error("expected pre-open close to reject");
	} finally {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket = realWebSocket;
	}
});

Deno.test("openWebSocketChannel cancellation joins close and detaches callbacks", async () => {
	const sockets: FakeWebSocket[] = [];
	class PendingWebSocket extends FakeWebSocket {
		constructor(_url: string) {
			super();
			this.readyState = WebSocket.CONNECTING;
			this.autoClose = false;
			sockets.push(this);
		}
	}
	try {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket =
			PendingWebSocket as unknown as typeof WebSocket;
		const controller = new AbortController();
		const opened = openWebSocketChannel("ws://example.invalid", { closeTimeoutMs: 100 }, controller.signal);
		controller.abort();
		assertEquals(sockets[0].closeCalls, 1);
		let settled = false;
		void opened.catch(() => settled = true);
		await new Promise((resolve) => setTimeout(resolve, 0));
		assertEquals(settled, false);
		sockets[0].finishClose(true);
		await opened.catch((error) => assertIncludes(String(error), "host released while dialing"));
		assertEquals(sockets[0].onopen, null);
		assertEquals(sockets[0].onclose, null);
		assertEquals(sockets[0].onerror, null);
	} finally {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket = realWebSocket;
	}
});

Deno.test("openWebSocketChannel attaches a synchronous cancel refusal", async () => {
	const refusal = new Error("pending WebSocket close refused");
	class RefusingPendingWebSocket extends FakeWebSocket {
		constructor(_url: string) {
			super();
			this.readyState = WebSocket.CONNECTING;
		}
		override close(): void {
			throw refusal;
		}
	}
	try {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket =
			RefusingPendingWebSocket as unknown as typeof WebSocket;
		const controller = new AbortController();
		const opened = openWebSocketChannel("ws://example.invalid", undefined, controller.signal);
		controller.abort();
		let observed: unknown;
		await opened.catch((error) => observed = error);
		assertEquals(secondaryFailures(observed)[0], refusal);
	} finally {
		(globalThis as unknown as { WebSocket: typeof WebSocket }).WebSocket = realWebSocket;
	}
});
