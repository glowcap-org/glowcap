// A controllable socket shared by byte channel, relay and registration tests.
// Use real events and EventTarget so listener removal and once work as on the web.
export class FakeWebSocket extends EventTarget implements WebSocket {
	static readonly CONNECTING = 0;
	static readonly OPEN = 1;
	static readonly CLOSING = 2;
	static readonly CLOSED = 3;
	readonly CONNECTING = FakeWebSocket.CONNECTING;
	readonly OPEN = FakeWebSocket.OPEN;
	readonly CLOSING = FakeWebSocket.CLOSING;
	readonly CLOSED = FakeWebSocket.CLOSED;
	readonly protocol = "";
	readonly extensions = "";
	binaryType: BinaryType = "blob";
	readyState: WebSocket["readyState"] = WebSocket.OPEN;
	bufferedAmount = 0;
	onmessage: WebSocket["onmessage"] = null;
	onclose: WebSocket["onclose"] = null;
	onerror: WebSocket["onerror"] = null;
	onopen: WebSocket["onopen"] = null;
	closeCode: number | undefined;
	closeReason: string | undefined;
	sendBufferedAmount = 0;
	readonly sent: Uint8Array[] = [];
	closeCalls = 0;
	autoClose = true;

	readonly url: string;
	constructor(url: string | URL = "") {
		super();
		this.url = String(url);
	}

	send(data: Parameters<WebSocket["send"]>[0]): void {
		if (!(data instanceof Uint8Array)) throw new TypeError("expected a byte channel write");
		this.sent.push(data);
		this.bufferedAmount = this.sendBufferedAmount;
	}

	close(code?: number, reason?: string): void {
		this.closeCalls++;
		this.closeCode = code;
		this.closeReason = reason;
		this.readyState = WebSocket.CLOSING;
		if (this.autoClose) this.finishClose();
	}

	finishClose(wasClean = true, code = this.closeCode ?? 1000, reason = this.closeReason ?? ""): void {
		this.readyState = WebSocket.CLOSED;
		const event = new CloseEvent("close", { wasClean, code, reason });
		this.onclose?.(event);
		this.dispatchEvent(event);
	}

	open(): void {
		this.readyState = WebSocket.OPEN;
		const event = new Event("open");
		this.onopen?.(event);
		this.dispatchEvent(event);
	}

	error(): void {
		const event = new Event("error");
		this.onerror?.(event);
		this.dispatchEvent(event);
	}

	message(data: number | string): void {
		const event = new MessageEvent("message", { data: typeof data === "number" ? new ArrayBuffer(data) : data });
		this.onmessage?.(event);
		this.dispatchEvent(event);
	}
}
