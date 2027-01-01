import { spawnWeb, webAnnouncements, webPort } from "../support/web_front.ts";
import { until } from "../support/wait.ts";
// A direct message between two browser tabs appears on the live timeline
// (ADR-0040).
//
// This is the whole point of the publishing half of the feed. A DM is a session
// between two members, formed by three-party introduction and held on the
// members' own hosts; the room server never carries a byte of it, so the room's
// own trace can never show it. Each tab publishes its own trace to the shared
// endpoint instead, on a socket that only goes one way, telemetry converges,
// the conversation stays direct.
//
// What this proves, watching the endpoint as a viewer would:
//
//   - the tabs' DM session reaches the feed at all, with the room off its path;
//   - the two producers' identical local session ids stay apart, because the
//     endpoint scopes each by the connection it arrived on;
//   - both tabs report the same session id for the DM and the same tag on each
//     message, so a viewer draws one conversation from its two observers;
//   - the room's own session and the tabs' sessions arrive on one feed;
//   - what a tab publishes is telemetry and not contents: its message records
//     carry the verb, the byte count, and the tag that folds the two ends
//     together, and none of them carries the bytes. A DM's other end never
//     agreed to appear on a shared timeline, so this tab does not put their
//     words there.
//
// The DM itself is `dm_tabs_proof.ts`'s scenario, run here for its
// telemetry; that test owns the claim that the message arrives.
//
// Needs deno, the wasm module (`zig build wasm-host`), the installed archives,
// and a Playwright Chromium (the devcontainer image ships one).
// Run: `zig build rooms-web-dm-trace`.

import { type Browser, chromium, type Page } from "playwright";
import { establishLocalSession } from "../support/session_setup.ts";
import { acquireTraceCapability, connectTraceViewer, tracePortOf } from "../trace/viewer.ts";
import { reapOwned } from "../support/children.ts";
import { waitForHttp } from "../support/rooms_server.ts";
import { fail } from "../support/fail.ts";
import { openDmTo } from "../scenes/harness.ts";

const ROOT = new URL("../../../../", import.meta.url).pathname;
const ROOM = "lobby";
const DM_TEXT = "hello over the direct line, and onto the timeline";

/** A viewer on the endpoint, exactly as ocapnviz connects: the WebSocket is
 * only the byte channel, and records arrive through an inbox capability after
 * enlivening the sturdyref the server announced. */
type Record_ = Record<string, unknown>;
function sessionOf(record: Record_): string {
	if (typeof record.session !== "string" || !record.session) fail("a timeline record lacks a session");
	return record.session;
}

async function watch(sturdyref: string): Promise<Record_[]> {
	const seen: Record_[] = [];
	await connectTraceViewer(sturdyref, (record) => seen.push(record));
	return seen;
}

async function joinAs(
	browser: Browser,
	port: number,
	nick: string,
	trace: string,
): Promise<Page> {
	const context = await browser.newContext();
	const tab = await context.newPage();
	tab.on("pageerror", (e) => console.error(`  [${nick} page error]`, e.message));
	await tab.goto(`http://127.0.0.1:${port}/`);
	await establishLocalSession(tab);
	await acquireTraceCapability(tab, trace);
	await tab.fill("#nick", nick);
	await tab.fill("#room", ROOM);
	await tab.click("#joinBtn");
	await tab.waitForSelector("[data-sendable] #line", { timeout: 60_000 }).catch(async () => {
		const status = await tab.textContent("#status").catch(() => "?");
		fail(`${nick} never joined; status="${status}"`);
	});
	return tab;
}

const deadline = setTimeout(() => fail("web-dm-trace scenario timed out after 150s"), 150_000);

// The room server serves the live timeline endpoint; rooms-web passes its own
// environment to the child and answers `/trace` with the port, which is how each
// tab finds it without being told.
const web = spawnWeb({
	args: ["--transport=tcp", "0"],
	cwd: ROOT,
	env: { GLOWCAP_ROOMS_CAPABILITIES: "trace", GLOWCAP_ROOMS_TRACE_PORT: "0" },
	stdout: "piped",
	stderr: "piped",
});
const traceRef = webAnnouncements(web).line("ROOMS-TRACE-LISTENING", "rooms-web");
const httpPort = await webPort(web);

let browser: Browser | null = null;
try {
	await waitForHttp(httpPort);

	const served = await fetch(`http://127.0.0.1:${httpPort}/trace`);
	const servedPort = (await served.text()).trim();
	const seen = await watch(await traceRef);
	const trace = await traceRef;
	const tracePort = tracePortOf(trace);
	if (servedPort !== String(tracePort)) {
		fail(`the page is told the endpoint is on ${servedPort}, not ${tracePort}`);
	}

	browser = await chromium.launch({ args: ["--no-sandbox"] });
	const alice = await joinAs(browser, httpPort, "web-alice", trace);
	const bob = await joinAs(browser, httpPort, "web-bob", trace);

	// Alice cold-dials Bob off-room and sends. Bob renders it, which is when the
	// direct session has certainly carried traffic on both sides.
	await openDmTo(alice, "web-bob");
	await alice.fill("#line", DM_TEXT);
	await alice.press("#line", "Enter");
	await openDmTo(bob, "web-alice");
	await bob.waitForFunction(
		(t) => [...document.querySelectorAll(".bubble")].some((b) => b.textContent?.includes(t)),
		DM_TEXT,
		{ timeout: 30_000 },
	).catch(() => fail("Bob never received the direct message, so there was no DM to trace"));

	// The tabs' publishers reach the endpoint on their own time. Everything
	// below reads what they sent, so wait for it: two producers' sessions and a
	// direct message on the feed.
	await until(
		() =>
			seen.some((r) => r.kind === "ocapn.session-opened") &&
			seen.some((r) => r.kind === "ocapn.message-decoded" && r.op === "dm") &&
			new Set(
					seen.filter((r) => r.kind === "ocapn.session-opened").map((r) => sessionOf(r).split("/")[0]),
				).size >= 2,
		"both tabs' sessions and a direct message to reach the live timeline endpoint",
	);

	const opens = seen.filter((r) => r.kind === "ocapn.session-opened");
	if (opens.length === 0) fail("no sessions reached the live timeline endpoint at all");

	// The room's own producer and both tabs' producers are on one feed, and the
	// endpoint has kept their session ids apart: every id is scoped by the
	// connection it arrived on, and both tabs number their own sessions from one.
	const scopes = new Set(opens.map((r) => sessionOf(r).split("/")[0]));
	if (scopes.size < 2) {
		fail(
			`every session on the feed came from one producer scope (${[...scopes]}), so the ` +
				"tabs published nothing",
		);
	}
	// Topology replay and later metadata can announce the same session again.
	// A collision changes its endpoints or negotiated identity, not its label.
	const identities = new Map<string, Record_>();
	for (const open of opens) {
		const id = sessionOf(open);
		const previous = identities.get(id);
		for (const field of ["a", "b", "session_id"]) {
			if (previous?.[field] != null && open[field] != null && previous[field] !== open[field]) {
				fail(`two sessions collided on ${id}: ${field} changed`);
			}
		}
		identities.set(id, { ...previous, ...open });
	}

	// The direct session is the one carrying the `dm` verb. Browser producers
	// label themselves with their granted nickname, just as the server labels itself.
	const dmTraffic = seen.filter(
		(r) => r.kind === "ocapn.message-decoded" && r.op === "dm",
	);
	if (dmTraffic.length === 0) {
		fail(
			"no direct message reached the timeline: " +
				JSON.stringify(
					opens.map((r) => ({ id: r.session, a_label: r.a_label, b: r.b })),
				),
		);
	}
	// Telemetry, not contents. The trace tap can forward each frame's bytes,
	// and these records are exactly the ones that would carry a direct
	// message's text. What survives the cap is what a timeline needs: the
	// verb, the true byte count, and the tag both ends derive from the same
	// frame. That tag joins two sightings into one conversation.
	const tags = new Map<string, Set<string>>();
	for (const record of dmTraffic) {
		if (record.bytes_b64 !== undefined || record.summary !== undefined) {
			fail("a tab published a direct message's own bytes to the shared timeline");
		}
		if (typeof record.digest !== "string" || record.digest === "") {
			fail(`a message record arrived with no tag to fold the two ends on: ${JSON.stringify(record)}`);
		}
		if (typeof record.len !== "number" || !Number.isSafeInteger(record.len) || record.len <= 0) {
			fail(`a message record arrived with no byte count: ${JSON.stringify(record)}`);
		}
		const id = sessionOf(record);
		const end = tags.get(id) ?? new Set<string>();
		end.add(record.digest);
		tags.set(id, end);
	}

	// Both ends should describe one conversation. The room itself never sees the DM.
	let sessionId: string | undefined;
	for (const id of tags.keys()) {
		const open = identities.get(id);
		if (!open) fail("the direct session " + id + " carried traffic with no open");
		if (open.a_label !== "web-alice" && open.a_label !== "web-bob") {
			fail("the direct message was drawn on the wrong session: " + id);
		}
		if (typeof open.session_id !== "string" || !/^[0-9a-f]{64}$/.test(open.session_id)) {
			fail("the direct session carried no session id: " + id);
		}
		if (sessionId !== undefined && sessionId !== open.session_id) {
			fail("the ends of one direct conversation reported different session ids");
		}
		sessionId = open.session_id;
	}
	if (!sessionId) fail("no direct session id reached the timeline");
	if (tags.size === 2) {
		const [left, right] = tags.values();
		if (![...left].some((tag) => right.has(tag))) {
			fail("the two ends of the direct conversation shared no message tag, so a viewer could not fold them");
		}
	}

	// And a human can read who it is with: each end names its partner, and both
	// namings reach the feed because neither view is dropped.
	const named = seen.some(
		(r) =>
			r.kind === "ocapn.session-meta" &&
			tags.has(sessionOf(r)) &&
			typeof r.meta === "object" && r.meta !== null && "label" in r.meta && typeof r.meta.label === "string",
	);
	if (!named) fail("the direct session reached the timeline with no partner name on it");

	console.log(
		`PASS: a browser-to-browser direct message reached the live timeline — ${opens.length} ` +
			`sessions from ${scopes.size} producers on one feed, the room out of the DM's path, ` +
			`the direct conversation carried from ${tags.size} end(s) under one ` +
			`session id ${sessionId.slice(0, 12)}… with ${dmTraffic.length} message records on it`,
	);
} finally {
	clearTimeout(deadline);
	if (browser) await browser.close().catch(() => {});
	await reapOwned();
}
Deno.exit(0);
