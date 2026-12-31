// Server locator reads across Wasm and the permission advice layered over failed reads.
import { assertEquals } from "../../support/assert.ts";
import {
	locateRoomsServer,
	probeOutcome,
	probeServer,
	type ServerLocatorReply,
	type Tested,
	testShown,
} from "../../../web/ui/server/server_probe.ts";
import type { LocalNetworkPermission } from "../../../web/ui/server/local_network.ts";
import { initializeApplication } from "../../support/application.ts";

/** What each kind of read meets: the anonymous one, the one with the login,
 * and the one that only learns whether anything answers. */
type Reads = Partial<Record<"anonymous" | "signedIn" | "blind", Response>>;

Deno.test("the Rust locator tells apart why a server could not be read", async () => {
	await initializeApplication();
	const saved = globalThis.fetch;
	const savedTimeout = AbortSignal.timeout;
	const base = "https://rooms.example/app/";
	const answers: ServerLocatorReply = { kind: "answers", directory: "ocapn://dir.iroh" };
	const redirect = Object.defineProperty(new Response(null), "type", { value: "opaqueredirect" });
	const cases: [Reads, ServerLocatorReply, string][] = [
		[{ anonymous: new Response("ocapn://dir.iroh\n") }, answers, "anonymous"],
		[{ anonymous: new Response("\n") }, { kind: "elsewhere" }, "anonymous"],
		[{ anonymous: new Response("<title>Rooms</title>") }, { kind: "elsewhere" }, "anonymous"],
		[{ anonymous: new Response("", { status: 404 }) }, { kind: "elsewhere" }, "anonymous"],
		[{ anonymous: new Response("", { status: 503 }) }, { kind: "refused", status: 503 }, "anonymous"],
		[{ anonymous: new Response("", { status: 403 }) }, { kind: "refused", status: 403 }, "anonymous signedIn"],
		[
			{ anonymous: new Response("", { status: 401 }), signedIn: new Response("ocapn://dir.iroh\n") },
			answers,
			"anonymous signedIn",
		],
		[{ signedIn: new Response("ocapn://dir.iroh\n") }, answers, "anonymous signedIn"],
		[{ signedIn: redirect }, { kind: "redirected" }, "anonymous signedIn"],
		[{ blind: new Response("") }, { kind: "hidden" }, "anonymous signedIn blind"],
		[{}, { kind: "unreachable" }, "anonymous signedIn blind"],
	];
	try {
		for (const [reads, expected, order] of cases) {
			const asked: string[] = [];
			globalThis.fetch = (address, options) => {
				assertEquals(address, base + "locator");
				const read = options?.mode === "no-cors"
					? "blind"
					: options?.credentials === "include"
					? "signedIn"
					: "anonymous";
				asked.push(read);
				const response = reads[read];
				return response == null ? Promise.reject(new TypeError("Failed to fetch")) : Promise.resolve(response);
			};
			assertEquals(await locateRoomsServer(base), expected);
			assertEquals(asked.join(" "), order);
		}

		const controller = new AbortController();
		AbortSignal.timeout = () => controller.signal;
		globalThis.fetch = () =>
			Promise.resolve(
				new Response(
					new ReadableStream({
						start(stream) {
							controller.signal.addEventListener("abort", () => stream.error(controller.signal.reason), {
								once: true,
							});
							queueMicrotask(() => controller.abort());
						},
					}),
				),
			);
		assertEquals(await locateRoomsServer(base), { kind: "timedOut" });
	} finally {
		globalThis.fetch = saved;
		AbortSignal.timeout = savedTimeout;
	}
});

Deno.test("a locator failure checks browser permission for a local server", async () => {
	const base = "http://127.0.0.1:8080/rooms/";
	const unreachable = (): Promise<ServerLocatorReply> => Promise.resolve({ kind: "unreachable" });
	const asks = () => Promise.resolve<LocalNetworkPermission>("prompt");
	assertEquals(await probeServer(base, unreachable, asks), { kind: "blocked", permission: "prompt" });
	const allowed = () => Promise.resolve<LocalNetworkPermission>("granted");
	assertEquals(await probeServer(base, unreachable, allowed), { kind: "unreachable" });
	const answers = (): Promise<ServerLocatorReply> =>
		Promise.resolve({ kind: "answers", directory: "ocapn://dir.iroh" });
	assertEquals(await probeServer(base, answers, asks), { kind: "answers", directory: "ocapn://dir.iroh" });
});

Deno.test("a secure page names an insecure address only for a server the browser never lets it reach", async () => {
	const unreachable = (): Promise<ServerLocatorReply> => Promise.resolve({ kind: "unreachable" });
	const granted = () => Promise.resolve<LocalNetworkPermission>("granted");
	const probe = async (base: string, page: string) => (await probeServer(base, unreachable, granted, page)).kind;
	assertEquals(await probe("http://rooms.example/", "https:"), "insecure");
	assertEquals(await probe("https://rooms.example/", "https:"), "unreachable");
	assertEquals(await probe("http://rooms.example/", "http:"), "unreachable");
	assertEquals(await probe("http://127.0.0.1:8080/", "https:"), "unreachable");
	// A browser with no local network permission to give refuses the network too.
	const never = () => Promise.resolve<LocalNetworkPermission>(null);
	assertEquals(await probe("http://192.168.1.4/", "https:"), "unreachable");
	assertEquals((await probeServer("http://192.168.1.4/", unreachable, never, "https:")).kind, "insecure");
	assertEquals((await probeServer("http://127.0.0.1:8080/", unreachable, never, "https:")).kind, "unreachable");
});

Deno.test("a timed-out server check still checks local-network permission", async () => {
	const base = "http://127.0.0.1:8080/rooms/";
	const timedOut = (): Promise<ServerLocatorReply> => Promise.resolve({ kind: "timedOut" });
	for (const permission of ["prompt", "denied"] as const) {
		assertEquals(await probeServer(base, timedOut, () => Promise.resolve(permission)), {
			kind: "blocked",
			permission,
		});
	}
	for (const permission of ["granted", null] as const) {
		assertEquals(await probeServer(base, timedOut, () => Promise.resolve(permission)), { kind: "timedOut" });
	}
});

Deno.test("a probe that rejects is answered as its refusal, and one that answers is passed on", async () => {
	const refused = await probeOutcome("https://rooms.example/", () => Promise.reject(new Error("the read broke")));
	assertEquals(refused.kind, "refused");
	if (refused.kind === "refused") assertEquals(refused.why.length > 0, true);
	assertEquals(await probeOutcome("https://rooms.example/", () => Promise.resolve({ kind: "elsewhere" })), {
		kind: "said",
		said: { kind: "elsewhere" },
	});
});

Deno.test("a test result shows on the address it tested, and a failure withdraws an earlier pass", () => {
	const here = "https://rooms.example/";
	const there = "https://other.example/";
	const pass: Tested = {
		base: here,
		outcome: { kind: "said", said: { kind: "answers", directory: "ocapn://dir.iroh" } },
	};
	const refusal: Tested = { base: here, outcome: { kind: "refused", why: "the read broke" } };
	assertEquals(testShown(pass, here).said?.kind, "answers");
	assertEquals(testShown(pass, here).why, "");
	assertEquals(testShown(pass, there), { said: null, why: "" });
	assertEquals(testShown(refusal, here), { said: null, why: "the read broke" });
	assertEquals(testShown(refusal, there), { said: null, why: "" });
	assertEquals(testShown(null, here), { said: null, why: "" });
	// The latest test is the only one held: a refusal after a pass leaves no `said`.
	assertEquals(testShown(refusal, here).said, null);
});
