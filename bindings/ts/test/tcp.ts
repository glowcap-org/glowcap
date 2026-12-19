// Raw TCP peers for scenarios that control the other end of a session.
// Both Bun and Deno expose these streams, independent of their FFI adapters.
import { on, once } from "node:events";
import { connect, createServer, type Socket } from "node:net";

function channel(socket: Socket) {
	const chunks = socket[Symbol.asyncIterator]();
	return {
		async read(): Promise<Uint8Array | null> {
			const next = await chunks.next();
			return next.done ? null : next.value;
		},
		write(data: Uint8Array): Promise<void> {
			return new Promise((resolve, reject) => {
				socket.write(data, (error) => error ? reject(error) : resolve());
			});
		},
		close: () => {
			socket.destroy();
		},
	};
}

export type NetConn = ReturnType<typeof channel>;

export async function connectTcp(host: string, port: number): Promise<NetConn> {
	const socket = connect({ host, port });
	await once(socket, "connect");
	return channel(socket);
}

export async function listenLoopback() {
	const listener = createServer();
	listener.listen(0, "127.0.0.1");
	await once(listener, "listening");
	const addr = listener.address();
	if (!addr || typeof addr === "string") throw new Error("missing TCP address");
	const arrivals = on(listener, "connection", { close: ["close"] });
	return {
		port: addr.port,
		async accept(): Promise<NetConn> {
			const next = await arrivals.next();
			if (next.done) throw new Error("listener closed");
			return channel(next.value[0]);
		},
		close: () => {
			listener.close();
		},
	};
}
