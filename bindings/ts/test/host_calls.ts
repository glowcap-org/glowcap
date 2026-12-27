// Host and driver calls a test replaces, for an answer the real library gives
// rarely or never. Import this before anything opens an archive.
import { OK } from "@glowcap/abi";
import { ffi, type Ptr, type Symbols } from "../runtime/internal/ffi/runtime.ts";

let replaced: Symbols = {};

/** Every call as its archive has it. */
export const real: Symbols = {};

const dlopen = ffi.dlopen;
Object.assign(ffi, {
	dlopen(...opening: Parameters<typeof dlopen>): ReturnType<typeof dlopen> {
		const library = dlopen(...opening);
		return {
			close: () => library.close(),
			bind() {
				const opened = library.bind();
				Object.assign(real, opened);
				return new Proxy(opened, {
					get: (_target, name) => typeof name === "string" ? replaced[name] ?? opened[name] : undefined,
				});
			},
		};
	},
});

/** Run `body` with some calls replaced, beside those already replaced. */
export async function replacing(calls: Symbols, body: () => void | Promise<void>): Promise<void> {
	const outer = replaced;
	replaced = { ...outer, ...calls };
	try {
		await body();
	} finally {
		replaced = outer;
	}
}

export interface Report {
	readonly session: Ptr;
	readonly end: number;
}

/** Record each transport report, and answer it with `answer`. */
export function reporting(reports: Report[], answer: number): Symbols {
	return {
		glowcap_host_session_transport_closed(session: Ptr, _text, _length, end: number, _unwritten, out: Uint8Array) {
			reports.push({ session, end });
			new DataView(out.buffer, out.byteOffset).setUint32(0, answer, true);
			return OK;
		},
	};
}
