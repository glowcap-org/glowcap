import { spawnWeb, webPort } from "../support/web_front.ts";
// The rooms web page as a real browser peer, end to end. A headless Chromium
// loads the ACTUAL page rooms-web serves, the
// bundled `@glowcap/web` graph, `glowcap_host.wasm`, and the UI, joins a
// room, sends a line, and sees the room echo it back. Every hop is the shipped
// path: its managed Wasm owner retains exact authority, runs receipt-backed
// effects and dials the room server through rooms-web's `/relay`. The UI
// projects the managed workspace and its admitted activity.
//
// Before that it watches the load itself, frame by frame from the first one,
// because what a reader sees on the way in is part of the page too: the screen
// that stands in while the peer opens has to be there, and the message meant for
// a browser that cannot run this page must never appear on one that can.
//
// It then holds the two rails that flank the conversation, the rooms and
// direct-message list, and the roster, to the promises they make on both
// layouts. A real browser is the only place any of this can be checked: every
// one of them is about what a reader can see or reach, and a stylesheet read on
// its own says nothing about either.
//
// Needs deno, the wasm module (`zig build wasm-host`), the installed archives
// (the web front and room server run Rust), and a Playwright Chromium
// (the devcontainer image ships one).
// Run: `zig build rooms-web-page`.

import { chromium } from "playwright";
import { fail } from "../support/fail.ts";
import { ROOT, SERVER } from "../support/paths.ts";
import { nonEphemeralPort } from "../../../../bindings/ts/test/ports.ts";
import { waitForHttp } from "../support/rooms_server.ts";
import * as opening from "../page/opening.ts";
import { proveProxySignIn } from "../page/proxy_sign_in.ts";
import { proveFocusKeepsMobileViewport } from "../page/mobile_controls.ts";
import * as firstRail from "../page/first_rail.ts";
import * as details from "../page/details.ts";
import { installDraftSpeech, proveDraftSpeech } from "../page/draft_speech.ts";
import * as rails from "../page/rails.ts";
import * as completion from "../page/completion.ts";
import * as fieldOffers from "../page/field_offers.ts";
import * as files from "../page/files.ts";
import * as layout from "../page/layout.ts";
import * as logTravel from "../page/log_travel.ts";
import * as phoneCover from "../page/phone_cover.ts";
import * as touchTargets from "../page/touch_targets.ts";
import * as foreign from "../page/foreign.ts";
import * as directories from "../page/directories.ts";
import * as standing from "../page/standing.ts";
import * as operations from "../page/operations.ts";
import * as registration from "../page/registration.ts";
import * as memberCard from "../page/member_card.ts";
import { recordNotices } from "../page/harness.ts";
import { reapOwned, spawnOwned } from "../support/children.ts";

// The Operations scene needs the room server started with every operator
// capability and somewhere their swiss numbers persist, so the scene can
// read what the server printed. The state directory is this test's to remove.
// The trace port is asked for as 0 and `/trace` answers the one the room server
// bound, which is how the page's take of the trace capability finds the
// endpoint to present the swiss to.
const opsState = await Deno.makeTempDir({ prefix: "glowcap-rooms-page-ops-" });
const foreignState = await Deno.makeTempDir({ prefix: "glowcap-rooms-page-foreign-" });
// The home and foreign room servers are each stopped and stood back up on the
// port the page holds for them, so these two numbers are chosen ahead of their
// children. The home server's supervisor respawns it with the arguments it
// started with, so port 0 would bring it back somewhere the page cannot find.
const homeRoomPort = nonEphemeralPort();
const foreignRoomPort = nonEphemeralPort();
// This proof binds the hanging listener itself, so it reads the port it got.
const hang = Deno.listen({ hostname: "127.0.0.1", port: 0 });
const hangPort = (hang.addr as Deno.NetAddr).port;
const held: Deno.Conn[] = [];
const holding = (async () => {
	try {
		for await (const conn of hang) held.push(conn);
	} catch {
		// Closed when the scenario ends.
	}
})();

// A second authority, not another room on the page's own server. The browser
// relay is explicitly allowed to reach this one TCP peer for the scenario;
// production cross-server joins use authenticated iroh, whose destinations do
// not need an address allow-list.
const foreignRoom = spawnOwned(SERVER, {
	args: ["--transport=tcp", `--port=${foreignRoomPort}`, `--state=${foreignState}`],
	cwd: ROOT,
	stdout: "null",
	stderr: "inherit",
});

const front = spawnWeb({
	// The secure-origin proof opens this front at a network address, so it
	// listens beyond loopback.
	args: ["--transport=tcp", "--http-bind=0.0.0.0", String(homeRoomPort)],
	cwd: ROOT,
	env: {
		GLOWCAP_RELAY_TCP_PEERS: `127.0.0.1:${foreignRoomPort},127.0.0.1:${hangPort}`,
		GLOWCAP_ROOMS_STATE: opsState,
		GLOWCAP_ROOMS_CAPABILITIES: "all",
		GLOWCAP_ROOMS_TRACE_PORT: "0",
	},
	stdout: "piped",
	stderr: "inherit",
});
const httpPort = await webPort(front);

// The scenario's own deadline. A throw from a timer does not reach the try
// below, so the `finally` there cleans up nothing on this path. What reaps the
// servers instead is `support/children.ts`, which answers the uncaught error
// this raises.
// The timeout names the phase it interrupted and how long each finished phase
// took, so one failed run says where it stopped instead of only that it did.
// A healthy local run takes about 220s, most of it the page's own reconnect and
// observation timers. The deadline leaves a runner twice as slow room to
// finish, and the step's wrapper deadline sits just above it.
const scenarioSeconds = 450;
const seconds = (since: number) => ((performance.now() - since) / 1000).toFixed(1);
const finished: string[] = [];
let running = "startup";
const deadline = setTimeout(
	() =>
		fail(
			`web-page scenario timed out after ${scenarioSeconds}s in ${running}; finished: ${
				finished.join(", ") || "none"
			}`,
		),
	scenarioSeconds * 1000,
);
async function phase<T>(name: string, work: () => Promise<T>): Promise<T> {
	running = name;
	const at = performance.now();
	let result: T;
	try {
		result = await work();
	} catch (error) {
		for (const context of browser?.contexts() ?? []) {
			for (const page of context.pages()) {
				const state = await page.evaluate(() => ({
					url: location.href,
					room: document.getElementById("roomName")?.textContent,
					members: document.getElementById("members")?.textContent,
					standing: document.getElementById("standingBtn")?.textContent,
					roomStanding: document.getElementById("roomStanding")?.parentElement?.textContent,
					toasts: document.getElementById("toasts")?.textContent,
					notices: (globalThis as { proofNotices?: string[] }).proofNotices,
					rooms: document.getElementById("roomList")?.textContent,
					input: (document.getElementById("newRoomInput") as HTMLInputElement | null)?.value,
					composer: (() => {
						const line = document.getElementById("line") as HTMLTextAreaElement | null;
						// The bar's text carries a send refusal and its cooldown.
						const bar = document.querySelector(".composer")?.textContent?.slice(0, 500);
						return line == null ? null : { value: line.value, disabled: line.disabled, bar };
					})(),
					// The join card carries a refused or still-running join's own words.
					join: document.getElementById("joinScreen")?.textContent?.slice(0, 1000),
					log: document.getElementById("log")?.textContent?.slice(-4000),
				})).catch(() => ({ url: page.url(), unavailable: true }));
				console.error(`PAGE-STATE ${name}: ${JSON.stringify(state)}`);
			}
		}
		throw error;
	}
	finished.push(`${name} ${seconds(at)}s`);
	return result;
}

let browser: Awaited<ReturnType<typeof chromium.launch>> | null = null;

try {
	await waitForHttp(httpPort);
	const activeBrowser = await chromium.launch({ args: ["--no-sandbox"] });
	browser = activeBrowser;
	const tab = await activeBrowser.newPage();
	await installDraftSpeech(tab);
	await recordNotices(tab);
	const invalidMarkup: string[] = [];
	// Mirror the page's own console and crashes into this proof's output: a
	// scene that times out otherwise reports only the selector it never saw,
	// while the page has been saying exactly what went wrong the whole time.
	tab.on("console", (message) => {
		if (message.type() === "error" || message.type() === "warning") {
			const said = message.text();
			console.error(`PAGE-CONSOLE ${message.type()}: ${said}`);
			if (said.includes("cannot be a descendant") || said.includes("cannot contain a nested")) {
				invalidMarkup.push(said);
			}
		}
	});
	tab.on("pageerror", (error) => console.error(`PAGE-ERROR: ${error.message}`));

	// One conversation, driven in order: each phase leaves the page where the
	// next one expects to find it, which is why they are calls in a list rather
	// than tests that could be run on their own.
	await phase("opening", () => opening.run(tab, httpPort, activeBrowser));
	await phase("draft speech", () => proveDraftSpeech(tab));
	await phase("mobile focus", () => proveFocusKeepsMobileViewport(activeBrowser, httpPort));
	await phase("first rail", () => firstRail.run(tab));
	await phase("details", () => details.run(tab));
	const second = await phase("rails", () => rails.run(tab, activeBrowser, httpPort));
	await phase("field offers", () => fieldOffers.run(tab));
	await phase("completion", () => completion.run(tab, second));
	const descendersIntact = await phase("files", () => files.run(tab, second));
	await phase("layout", () => layout.run(tab, second, descendersIntact));
	const foreignLocator = await phase("foreign", () => foreign.run(tab, httpPort, foreignRoomPort, hangPort));
	await phase("directories", () =>
		directories.run(
			tab,
			second,
			foreignLocator,
			foreignRoom,
			foreignState,
			foreignRoomPort,
			front,
			descendersIntact,
		));
	await phase("standing", () => standing.run(tab, foreignLocator, httpPort, activeBrowser, second));
	await phase("operations", () => operations.run(tab, opsState, foreignLocator));
	await phase("registration", () => registration.run(tab));
	await phase("member card", () => memberCard.run(tab));
	await phase("log travel", () => logTravel.run(activeBrowser, httpPort));
	await phase("phone cover", () => phoneCover.run(activeBrowser, httpPort));
	await phase("touch targets", () => touchTargets.run(activeBrowser, httpPort));
	await phase("sign-in", () => proveProxySignIn(activeBrowser, httpPort));
	if (invalidMarkup.length !== 0) {
		fail(`the page rendered invalid nested markup: ${invalidMarkup.join(" | ")}`);
	}

	console.log(
		"PASS: the rooms page ran as a browser peer through every phase of one " +
			"conversation — joining, completing, posting and changing files, holding " +
			"two rooms and two directories at once, saying where its reader stands, " +
			"holding the operator capabilities over its own server, and recognizing " +
			"one person across the directory-scoped names both doors use",
	);
} finally {
	clearTimeout(deadline);
	for (const conn of held) {
		try {
			conn.close();
		} catch {
			// already gone
		}
	}
	try {
		hang.close();
	} catch {
		// already gone
	}
	await holding.catch(() => {});
	if (browser) await browser.close().catch(() => {});
	await reapOwned();
	await Deno.remove(opsState, { recursive: true }).catch(() => {});
	await Deno.remove(foreignState, { recursive: true }).catch(() => {});
}
Deno.exit(0);
