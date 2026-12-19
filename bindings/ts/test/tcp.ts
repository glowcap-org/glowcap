// Raw loopback peers for Deno scenarios that control the other end of a session.
import { BINDING_STREAM_READ_CHUNK_BYTES } from "@glowcap/abi";

function close(resource: Deno.TcpConn | Deno.TcpListener): void {
	try {
		resource.close();
	} catch (error) {
		if (!(error instanceof Deno.errors.BadResource)) throw error;
	}
}

function channel(conn: Deno.TcpConn) {
	return {
		async read(): Promise<Uint8Array | null> {
			const buf = new Uint8Array(BINDING_STREAM_READ_CHUNK_BYTES);
			const n = await conn.read(buf);
			return n === null ? null : buf.subarray(0, n);
		},
		async write(data: Uint8Array): Promise<void> {
			let off = 0;
			while (off < data.length) off += await conn.write(data.subarray(off));
		},
		close: () => close(conn),
	};
}

export type NetConn = ReturnType<typeof channel>;

export async function connectTcp(hostname: string, port: number): Promise<NetConn> {
	return channel(await Deno.connect({ hostname, port }));
}

export function listenLoopback() {
	const listener = Deno.listen({ hostname: "127.0.0.1", port: 0 });
	return {
		port: listener.addr.port,
		accept: async () => channel(await listener.accept()),
		close: () => close(listener),
	};
}
