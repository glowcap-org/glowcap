// A successful build is not enough. A bundler may leave host-runtime imports
// external and let the browser fail only after deployment. Build and inspect
// the exact minified graph that the browser would receive.
//
// The graph is layered at the waits a reader can name. `page.js` plus the
// modules it statically imports is boot: the opening screen covers that, the
// wasm runtime, and the next named chunk. A returning visit then loads
// `App-*` (the app over an open session). The generated Rust application glue loads
// with the Wasm artifact after the opening screen. Session choice, Settings panels, Operations,
// each pane, the directory's operator and inspect halves, a live object's opened
// view, and the parts catalog stay off that path until the control that opens
// them. A direct line's reconnect waits for a direct conversation, and the
// views of a line's live objects wait for the first line that links one. Gzip is
// summed per chunk, so a split graph compresses a little less than the same
// bytes in one file.

import { ROOT, WEB } from "../support/paths.ts";
import { bundleGraph, closure } from "../support/bundle_graph.ts";
import { denoBrowserSource } from "../support/deno_browser_source.ts";

const WEB_ROOT = `${ROOT}apps/rooms/web/`;

const NAMED_CHUNKS = [
	"rooms_browser-",
	"SessionSetup-",
	"App-",
	"OpsPage-",
	"KitchenBundle-",
	"Listeners-",
	"Gateway-",
	"Peering-",
	"Trace-",
	"Operator-",
	"Deployment-",
	"Diagnostics-",
	"LiveOpened-",
	"DirectConversationSessions-",
	"LiveLine-",
	"Holdings-",
	"Session-",
	"ConvBody-",
	"DirectoryBody-",
	"MemberBody-",
	"HelpPanel-",
] as const;

/** Payload ceilings protect the two waits visible on an ordinary visit: boot
 * reaches the opening screen, while returning adds the app over
 * an open session. Named operations and setup chunks remain outside both graphs. A new
 * feature must fit that loading model or change it. This test is
 * not a changelog for incremental budget raises. */
const MAX_BOOT_MINIFIED_BYTES = 826_000;
const MAX_BOOT_GZIP_BYTES = 265_000;
const MAX_RETURNING_MINIFIED_BYTES = 1_148_000;
const MAX_RETURNING_GZIP_BYTES = 370_000;
const MAX_KITCHEN_BUNDLE_BYTES = 31_000;
const MAX_SESSION_SETUP_BYTES = 8_000;
/** What opening each of these fetches, compressed, once a session is on screen.
 * A visit names every chunk it asks for, and counts all that those bring, so
 * neither words another page owns nor a second download can ride along unseen. */
const MAX_OPENED_GZIP_BYTES: Readonly<Record<string, { chunks: readonly string[]; gzip: number }>> = {
	"Operations, listeners": { chunks: ["OpsPage-", "Listeners-"], gzip: 9_700 },
	"Operations, IRC": { chunks: ["OpsPage-", "Gateway-"], gzip: 13_700 },
	"Operations, peering": { chunks: ["OpsPage-", "Peering-"], gzip: 10_300 },
	"Operations, trace": { chunks: ["OpsPage-", "Trace-"], gzip: 7_800 },
	"Operations, diagnostics": { chunks: ["OpsPage-", "Diagnostics-", "Standing-"], gzip: 15_200 },
	"Operations, operator": { chunks: ["OpsPage-", "Operator-", "Standing-", "operator_reader-"], gzip: 32_500 },
	"Operations, deployment": { chunks: ["OpsPage-", "Deployment-"], gzip: 20_900 },
	"Settings, session": { chunks: ["Session-"], gzip: 28_000 },
	"Settings, holdings": { chunks: ["Holdings-"], gzip: 11_700 },
	"Settings, connection": { chunks: ["Connection-"], gzip: 6_800 },
	"Help": { chunks: ["HelpPanel-"], gzip: 3_200 },
	"A conversation's card": { chunks: ["ConvBody-"], gzip: 17_200 },
	"A room's moderation": { chunks: ["RoomModeration-"], gzip: 2_200 },
	"A line that links an object": { chunks: ["LiveLine-"], gzip: 15_900 },
	"A linked object": { chunks: ["LiveLine-", "LiveOpened-"], gzip: 31_800 },
	"A direct line's sessions": { chunks: ["DirectConversationSessions-"], gzip: 17_800 },
};

Deno.test("bundle accounting follows ESM edges across minifiers and rejects unresolved imports", () => {
	const sources = new Map([
		[
			"page.js",
			`import './side.js'; export { value } from "./shared.js"; import('./lazy.js');
			const text = 'from"./fiction.js"'; /* import './comment.js' */`,
		],
		["side.js", 'import"./shared.js";'],
		["shared.js", "export const value = 1;"],
		["lazy.js", "console.log(import.meta.url); import(runtimeRoute);"],
	]);
	const boot = [...closure("page.js", bundleGraph(sources))].sort();
	if (boot.join() !== "page.js,shared.js,side.js") throw new Error(`wrong boot graph: ${boot}`);
	for (
		const source of [
			`import './missing.js'`,
			`export * from 'node:fs'`,
			`import('bun:ffi')`,
			`import 'react'`,
			`import('https://example.test/module.js')`,
		]
	) {
		let refused = false;
		try {
			bundleGraph(new Map([["page.js", source]]));
		} catch {
			refused = true;
		}
		if (!refused) throw new Error(`bundle inspection accepted ${source}`);
	}
});

async function gzipBytes(bytes: Uint8Array): Promise<number> {
	const own = new Uint8Array(bytes.byteLength);
	own.set(bytes);
	return (await new Response(
		new Blob([own.buffer]).stream().pipeThrough(new CompressionStream("gzip")),
	).arrayBuffer()).byteLength;
}

async function graphBytes(
	names: Iterable<string>,
	files: Map<string, Uint8Array>,
): Promise<{ minified: number; gzip: number }> {
	let minified = 0;
	let gzip = 0;
	for (const name of names) {
		const bytes = files.get(name);
		if (bytes == null) continue;
		minified += bytes.byteLength;
		gzip += await gzipBytes(bytes);
	}
	return { minified, gzip };
}

function namedSize(files: Map<string, Uint8Array>, prefix: string): number {
	let total = 0;
	for (const [name, bytes] of files) {
		if (name.startsWith(prefix)) total += bytes.byteLength;
	}
	return total;
}

for (const compiler of ["configured", "deno"] as const) {
	Deno.test(`the ${compiler} Rooms compiler publishes a complete graph within the payload budget`, async () => {
		const outdir = await Deno.makeTempDir({ prefix: "glowcap-rooms-bundle-test-" });
		try {
			const source = compiler === "deno" ? await denoBrowserSource(outdir) : WEB_ROOT;
			const built = await new Deno.Command(WEB, {
				args: [`--prepare=${outdir}/published`, `--assets=${source}`],
				stdout: "piped",
				stderr: "piped",
			}).output();
			if (!built.success) throw new Error(new TextDecoder().decode(built.stderr));
			const directory = `${outdir}/published/current`;
			const files = new Map<string, Uint8Array>();
			const sources = new Map<string, string>();
			for await (const entry of Deno.readDir(directory)) {
				if (!entry.isFile || !entry.name.endsWith(".js")) continue;
				const bytes = await Deno.readFile(`${directory}/${entry.name}`);
				const bundle = new TextDecoder().decode(bytes);
				files.set(entry.name, bytes);
				sources.set(entry.name, bundle);
			}
			if (!files.has("page.js")) throw new Error("the Rooms browser bundle produced no page entry");
			if (!files.has("ground.js")) throw new Error("the Rooms browser bundle produced no ground entry");
			for (const prefix of NAMED_CHUNKS) {
				if (namedSize(files, prefix) === 0) {
					throw new Error(`the Rooms browser bundle produced no ${prefix}* chunk`);
				}
			}
			const kitchenBytes = namedSize(files, "KitchenBundle-");
			if (kitchenBytes > MAX_KITCHEN_BUNDLE_BYTES) {
				throw new Error(`the async parts catalog is ${kitchenBytes} bytes; budget ${MAX_KITCHEN_BUNDLE_BYTES}`);
			}
			const sessionSetupBytes = namedSize(files, "SessionSetup-");
			if (sessionSetupBytes > MAX_SESSION_SETUP_BYTES) {
				throw new Error(`session choice is ${sessionSetupBytes} bytes; budget ${MAX_SESSION_SETUP_BYTES}`);
			}
			if (namedSize(files, "Directory-") > 0) {
				throw new Error("the directory pane shell must stay in the operations chunk");
			}
			const graph = bundleGraph(sources);
			for (const file of files.keys()) {
				if (
					file.startsWith("Operator-") &&
					[...closure(file, graph)].some((name) => name.startsWith("Deployment-"))
				) {
					throw new Error("Opening Operator must not load Deployment");
				}
			}
			const boot = closure("page.js", graph);
			if ([...boot].some((name) => NAMED_CHUNKS.some((prefix) => name.startsWith(prefix)))) {
				throw new Error(`boot statically includes a deferred chunk: ${[...boot].sort().join(", ")}`);
			}
			const app = [...files.keys()].find((name) => name.startsWith("App-"));
			if (app == null) throw new Error("the Rooms browser bundle produced no App chunk");
			const returning = new Set([...boot, ...closure(app, graph)]);
			if ([...returning].some((name) => name.startsWith("Holdings-") || name.startsWith("Session-"))) {
				throw new Error("the returning session graph includes a deferred Settings panel");
			}
			if ([...returning].some((name) => name.startsWith("HelpPanel-"))) {
				throw new Error("the returning session graph includes Help's text before Help opens");
			}
			if ([...returning].some((name) => name.startsWith("ConvBody-"))) {
				throw new Error(
					"the returning session graph includes the conversation card's body before a card opens",
				);
			}
			if ([...returning].some((name) => name.startsWith("DirectoryBody-") || name.startsWith("MemberBody-"))) {
				throw new Error("the returning session graph includes a card's body before that card opens");
			}
			if ([...returning].some((name) => name.startsWith("DirectConversationSessions-"))) {
				throw new Error("the returning session graph includes direct turn recovery before opening a DM");
			}
			const opened: string[] = [];
			const over: string[] = [];
			for (const [visit, budget] of Object.entries(MAX_OPENED_GZIP_BYTES)) {
				const brought = new Set<string>();
				for (const prefix of budget.chunks) {
					const part = [...files.keys()].find((name) => name.startsWith(prefix));
					if (part == null) throw new Error(`the Rooms browser bundle produced no ${prefix}* chunk`);
					for (const name of closure(part, graph)) if (!returning.has(name)) brought.add(name);
				}
				const { gzip } = await graphBytes(brought, files);
				opened.push(`${visit}: ${gzip}`);
				if (gzip > budget.gzip) {
					over.push(
						`${visit} fetches ${gzip} compressed bytes, budget ${budget.gzip}: ${
							[...brought].sort().join(", ")
						}`,
					);
				}
			}
			if (over.length > 0) throw new Error(over.join("\n"));
			const bootSize = await graphBytes(boot, files);
			if (bootSize.minified > MAX_BOOT_MINIFIED_BYTES) {
				throw new Error(`the boot graph is ${bootSize.minified} bytes; budget ${MAX_BOOT_MINIFIED_BYTES}`);
			}
			if (bootSize.gzip > MAX_BOOT_GZIP_BYTES) {
				throw new Error(`the compressed boot graph is ${bootSize.gzip} bytes; budget ${MAX_BOOT_GZIP_BYTES}`);
			}
			const returningSize = await graphBytes(returning, files);
			console.log(
				`Rooms payload bytes: boot ${JSON.stringify(bootSize)}, returning ${
					JSON.stringify(returningSize)
				}, opened ${opened.join(", ")}`,
			);
			if (returningSize.minified > MAX_RETURNING_MINIFIED_BYTES) {
				throw new Error(
					`the returning session graph is ${returningSize.minified} bytes; budget ${MAX_RETURNING_MINIFIED_BYTES}`,
				);
			}
			if (returningSize.gzip > MAX_RETURNING_GZIP_BYTES) {
				throw new Error(
					`the compressed returning session graph is ${returningSize.gzip} bytes; budget ${MAX_RETURNING_GZIP_BYTES}`,
				);
			}
		} finally {
			await Deno.remove(outdir, { recursive: true });
		}
	});
}
