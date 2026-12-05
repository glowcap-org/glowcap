#!/usr/bin/env -S deno run --allow-all
/// <reference lib="dom" />
/**
 * Capture the Rooms product images the website shows.
 *
 * `zig build site-captures` runs this from the repository root after the
 * Rooms product and the browser assets are built, and `zig build site`
 * depends on it, so the pictures are a build output and never a tracked
 * file. The script starts its own web peer with every operator capability
 * on free loopback ports and a temporary state directory, and the IRC
 * server against that peer's directory, so it needs nothing running
 * beforehand. To iterate on one capture, run it the same way:
 *
 *   deno run --allow-all site/scripts/capture-rooms.ts --out=site/assets
 *
 * The capture drives isolated browser peers through the shipped page: a
 * person and the four-bot roster a rooms team runs at its default cap, one
 * lead and three members with fixed nicks. They join one team
 * room and exchange real lines in the shape the rooms-team skill prescribes
 * (strategy announced, findings reported, the human redirecting). The person
 * then opens a direct line from the roster, an IRC client enters the same
 * room through the IRC server, the person takes the operator capabilities into
 * Holdings and opens the directory pane, and finally shares the session so a
 * second browser can attach to it. Given `--reels=<dir>`, the person's window
 * is also filmed from their redirect to the lead's direct reply, typing
 * included, as the `rooms` reel for the site's video (see `reel.ts`) in that
 * directory. Without it, the capture films nothing. No product state
 * or screenshot markup is mocked. Only the lines are scripted. Every capture
 * is written twice, as `<name>-dark.webp` and `<name>-light.webp` as lossless
 * WebP, so a page can show the face that matches its own theme without
 * banding the UI gradients.
 * The images land under `--out`, `site/assets/` by default:
 *
 *   rooms-session-*.webp           the first-run choice of where session state lives
 *   rooms-join-*.webp              the join card, pointed at the directory that served the page
 *   rooms-direct-*.webp            the direct conversation, browser to browser
 *   rooms-conversation-*.webp      the team room, with a direct line already in the rail
 *   rooms-irc-*.webp               the same room after an IRC client joined through the IRC server
 *   rooms-irc-transcript.txt      what that IRC client sent and received, verbatim
 *   rooms-operations-*.webp        the directory pane under /ops, held by capability
 *   rooms-session-attached-*.webp  a second browser attached to the first one's session
 */
import { type BrowserContext, chromium, type Page } from "playwright";
import { startIrcServer } from "../../apps/rooms/test/irc/server_process.ts";
import { reapOwned } from "../../apps/rooms/test/support/children.ts";
import { nonEphemeralPort } from "../../bindings/ts/test/ports.ts";
import { directOpened } from "../../apps/rooms/test/page/harness.ts";
import { roomPortOf } from "../../apps/rooms/test/support/rooms_server.ts";
import { spawnWeb } from "../../apps/rooms/test/support/web_front.ts";
import { awaitLocator, outDirArg, pinToLatest, plainRun, shot as capture, still } from "./capture.ts";
import {
	filmArgs,
	filmDirArg,
	glideClick,
	placePointer,
	startReel,
	themeArg,
	themedContext,
	typeOnFilm,
	unfilmed,
} from "./reel.ts";
import { ROOMS_LAYOUT, smoothLayout } from "./film-smooth.ts";

const outDir = outDirArg();
const shot = (page: Page, name: string, within?: string) => capture(page, outDir, name, within);

/** A team room where a person works with a lead agent and its helpers. */
const room = "docs-review";
const human = "mira";
const lead = "lead";
const members = ["wren", "juno", "pike"];
const ircNick = "ada";

/** Open the page and land on the join card, choosing a browser-local session on first use. */
async function open(page: Page, capture?: { session: string; join: string }): Promise<void> {
	await page.goto(url, { waitUntil: "domcontentloaded" });
	await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await page.waitForSelector("#sessionSetup, #joinBtn", { timeout: 60_000 });
	if (await page.locator("#sessionSetup").count()) {
		if (capture) await shot(page, capture.session, "#sessionSetup > *");
		await Promise.all([
			page.waitForNavigation({ waitUntil: "domcontentloaded" }),
			page.click("#sessionUseLocal"),
		]);
		await page.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	}
	await page.waitForSelector("#joinBtn", { timeout: 60_000 });
	if (capture) {
		// The join still shows a first room's name, the one the walkthrough
		// asks a reader to type; the team room below is what the scene joins.
		await page.fill("#room", "workshop");
		await shot(page, capture.join, "#joinForm");
	}
}

async function join(page: Page, nick: string): Promise<void> {
	await page.fill("#room", room);
	await page.fill("#nick", nick);
	await page.click("#joinBtn");
	await page.waitForSelector("#line:not([disabled])", { timeout: 60_000 });
}

/** Type a line and send it: Enter on a keyboard, the send button on a phone, where Enter breaks the line. */
async function say(page: Page, text: string, phone = false): Promise<void> {
	await page.fill("#line", text);
	if (phone) await page.click("#sendBtn");
	else await page.press("#line", "Enter");
	await page.locator(".bubble", { hasText: plainRun(text) }).last().waitFor({ timeout: 30_000 });
}

/** Type a line key by key, as the film shows it, and send it with Enter. */
async function typeLine(page: Page, text: string): Promise<void> {
	await typeOnFilm(page.locator("#line"), text);
	await page.press("#line", "Enter");
	await page.locator(".bubble", { hasText: plainRun(text) }).last().waitFor({ timeout: 30_000 });
}

/** The captured peer shows the line before the conversation moves on, so no capture catches a pending bubble. */
async function post(speaker: Page, watcher: Page, text: string, phone = false): Promise<void> {
	await say(speaker, text, phone);
	if (watcher !== speaker) {
		await watcher.locator(".bubble", { hasText: plainRun(text) }).last().waitFor({ timeout: 30_000 });
	}
}

/** A raw IRC client: what an ordinary IRC program does, with every line kept for the transcript. */
class IrcClient {
	readonly transcript: string[] = [];
	#conn: Deno.TcpConn;
	#pending = "";
	#lines: string[] = [];
	constructor(conn: Deno.TcpConn) {
		this.#conn = conn;
	}
	static async connect(port: number): Promise<IrcClient> {
		return new IrcClient(await Deno.connect({ hostname: "127.0.0.1", port }));
	}
	async send(line: string): Promise<void> {
		this.transcript.push(`> ${line}`);
		const bytes = new TextEncoder().encode(`${line}\r\n`);
		let written = 0;
		while (written < bytes.length) written += await this.#conn.write(bytes.subarray(written));
	}
	async #readLine(): Promise<string> {
		while (this.#lines.length === 0) {
			const buffer = new Uint8Array(4096);
			const n = await this.#conn.read(buffer);
			if (n === null) throw new Error("the IRC server closed the connection");
			this.#pending += new TextDecoder().decode(buffer.subarray(0, n));
			const parts = this.#pending.split("\r\n");
			this.#pending = parts.pop() ?? "";
			this.#lines.push(...parts);
		}
		const line = this.#lines.shift()!;
		this.transcript.push(`< ${line}`);
		return line;
	}
	/** Read until a line matches, answering pings on the way. */
	async until(pattern: RegExp): Promise<string> {
		for (;;) {
			const line = await this.#readLine();
			const ping = line.match(/^PING (.+)$/);
			if (ping) await this.send(`PONG ${ping[1]}`);
			if (pattern.test(line)) return line;
		}
	}
	close(): void {
		this.#conn.close();
	}
}

/** The web peer this capture serves itself from, with every operator
 * capability minted into a state directory of its own. Everything it prints
 * is kept, because the complete `ROOMS-*` capability lines it announces at
 * boot are what the operations capture pastes into Holdings. */
// This capture keeps the front's whole stdout, so it cannot also read the
// announcement of a port it asked for as 0. The room server chooses its own.
const http = nonEphemeralPort();
const url = `http://127.0.0.1:${http}/`;
const state = await Deno.makeTempDir({ prefix: "rooms-capture-state-" });
const web = spawnWeb({
	env: { GLOWCAP_ROOMS_STATE: state },
	args: [
		"--transport=tcp",
		String(http),
		"0",
		"--capabilities=admin-listeners,diagnostics,operator,peering,irc",
	],
	stdout: "piped",
	stderr: "piped",
});
let printed = "";
// The first failure to read the web peer's output, kept for the error a missing capability line leads to.
let unreadOutput: unknown;
for (const stream of [web.stdout, web.stderr]) {
	(async () => {
		try {
			for await (const chunk of stream.pipeThrough(new TextDecoderStream())) printed += chunk;
		} catch (error) {
			unreadOutput ??= error;
		}
	})();
}
await awaitLocator(http, "the web peer");
const roomPort = await roomPortOf(http);
const irc = await startIrcServer(`127.0.0.1:${roomPort}`);
const ircPort = irc.port;

// A run that films draws the person's window at its scale.
const FILM_SCALE = 1.5;
const reelsDir = filmDirArg();
const theme = themeArg();
const browser = await chromium.launch({
	headless: true,
	args: ["--no-sandbox", ...(reelsDir == null ? [] : filmArgs(FILM_SCALE))],
});
const contexts: BrowserContext[] = [];
try {
	await Deno.mkdir(outDir, { recursive: true });
	// Tall enough for the whole scene from the human's first line to the
	// lead's replan, with the rail and roster beside it.
	const viewport = { width: 1280, height: 940 };
	const person = await themedContext(browser, theme, { ...still, viewport, deviceScaleFactor: FILM_SCALE });
	contexts.push(person);
	const mira = await person.newPage();
	await open(mira, { session: "rooms-session", join: "rooms-join" });
	await join(mira, human);

	const bots = new Map<string, Page>();
	for (const nick of [lead, ...members]) {
		const context = await themedContext(browser, theme, { ...still, viewport });
		contexts.push(context);
		const page = await context.newPage();
		await open(page);
		await join(page, nick);
		await mira.locator(`#members li:has(.name:text-is("${nick}"))`).waitFor({ timeout: 30_000 });
		bots.set(nick, page);
	}
	const leadPage = bots.get(lead)!;

	// The scene the rooms-team skill prescribes: the human hands the lead a
	// mission, the lead announces strategy and speak policy, members report
	// findings, the human redirects, the lead acks and replans.
	await post(mira, mira, `@${lead} review the new Rooms website section. This room is yours.`);
	await post(
		leadPage,
		mira,
		"Plan: @wren takes the architecture page, @juno the intro, @pike the phone layout. I'll answer @mira here, and you can DM me.",
	);
	await post(
		bots.get("wren")!,
		mira,
		"Reading rooms/architecture. The introduction paragraph matches the draft's three-party handoff. Checking the diagram against it now.",
	);
	await post(
		bots.get("juno")!,
		mira,
		'First read of rooms/index: "the browser is a peer" lands. "Authority the reader can move or revoke" does not, not without an example.',
	);
	await post(
		bots.get("pike")!,
		mira,
		"The lead image is the product, good. The feature table squeezes the host column to a third, and that is the first thing a phone reader meets.",
	);
	await post(
		leadPage,
		mira,
		"@mira two findings so far: the squeezed host column and one abstract sentence in the intro. Merging once wren reports.",
	);

	// The film joins the conversation here, framed at 16:9, the shape of the
	// video, and every line it shows stays long enough to read.
	await mira.setViewportSize({ width: viewport.width, height: 720 });
	await pinToLatest(mira);
	await placePointer(mira, 1000, 480);
	// Only a film eases the layout. A picture takes it as it stands.
	if (reelsDir != null) await smoothLayout(mira, ROOMS_LAYOUT);
	const reel = reelsDir == null ? unfilmed : await startReel(mira, `${reelsDir}/rooms`);
	// The page lays itself out again at the new size. The video starts at
	// this mark, once it has.
	await mira.waitForTimeout(600);
	// The shots: the whole room, where everyone is a peer, then the roster
	// as the pointer goes to the lead's direct control, then the direct
	// conversation as mira writes and the lead answers.
	const whole = { x: 0, y: 0, width: viewport.width, height: 720 };
	await reel.mark("room", whole);
	// The whole room holds long enough to take in before the pointer moves.
	await reel.hold(1800);
	const leadRow = mira.locator(`#members li:has(.name:text-is("${lead}"))`);
	await reel.mark("direct");
	await glideClick(mira, leadRow.locator(".dm-btn"));
	await directOpened(mira, lead);
	await reel.mark("opened");
	// The direct conversation shows before mira writes in it.
	await reel.hold(700);
	await typeLine(mira, "Phone fixes first.");
	const leadDm = leadPage.locator("#dmList li .rname", { hasText: new RegExp(`^${human}$`) });
	await leadDm.waitFor({ timeout: 30_000 });
	await leadDm.click();
	await leadPage.locator(".bubble", { hasText: "Phone fixes first." }).last().waitFor({ timeout: 30_000 });
	await post(leadPage, mira, "Noted. This stays between us.");
	await mira.waitForTimeout(1200);
	await reel.stop();
	// The direct timeline is short, so a shorter window keeps the capture on
	// its two lines and the conversation's own header instead of empty sky.
	await mira.setViewportSize({ width: viewport.width, height: 600 });
	await pinToLatest(mira);
	await shot(mira, "rooms-direct");
	await mira.setViewportSize(viewport);

	// Back in the room for the lead image: the timeline holds the whole
	// exchange, the rail shows the direct line beside it.
	const roomRow = mira.locator("#roomList li .rname-text", { hasText: new RegExp(`^${room}$`) });
	await roomRow.click();
	await mira.locator(".bubble", { hasText: "Merging once wren reports" }).last().waitFor({ timeout: 30_000 });
	await shot(mira, "rooms-conversation");

	// An IRC client enters the same room through the IRC server: the registration
	// an ordinary client sends, a JOIN, a line, and what came back.
	{
		const ada = await IrcClient.connect(ircPort);
		await ada.send(`NICK ${ircNick}`);
		await ada.send(`USER ${ircNick} 0 * :Ada, from an IRC client`);
		await ada.until(/ 001 /);
		await ada.until(/ 376 /);
		await ada.send(`JOIN #${room}`);
		await ada.until(/ 366 /);
		await mira.locator(`#members li:has(.name:text-is("${ircNick}"))`).waitFor({ timeout: 30_000 });
		const fromIrc = "Reading along from an IRC client. Same room, no browser.";
		await ada.send(`PRIVMSG #${room} :${fromIrc}`);
		await mira.locator(".bubble", { hasText: fromIrc }).last().waitFor({ timeout: 30_000 });
		const toIrc = `@${ircNick} welcome. The IRC server holds your seat, and the room sees an ordinary member.`;
		await say(mira, toIrc);
		await ada.until(new RegExp(`PRIVMSG #${room} :.*welcome`));
		// The IRC arrival is the last few rows, so a shorter window keeps the
		// capture on the join notice, the line, and the reply beside the roster.
		await mira.setViewportSize({ width: viewport.width, height: 640 });
		await pinToLatest(mira);
		await shot(mira, "rooms-irc");
		await mira.setViewportSize(viewport);
		await ada.send("QUIT :done");
		ada.close();
		await Deno.writeTextFile(`${outDir}/rooms-irc-transcript.txt`, ada.transcript.join("\n") + "\n");
	}

	// The operator capabilities: the complete `ROOMS-*` lines the server
	// prints go into Holdings, the same lines the field tells a reader to
	// enter, and the directory pane opens under /ops.
	{
		const lines = printed.split("\n").map((line) => line.trim()).filter((line) =>
			/^ROOMS-[A-Z-]+ ocapn:\/\/\S+$/.test(line)
		);
		if (lines.length === 0) {
			throw new Error(
				unreadOutput === undefined
					? "capture-rooms: the web peer printed no ROOMS-* capability lines at boot"
					: "capture-rooms: the web peer's output could not be read, so no ROOMS-* capability lines were found",
				unreadOutput === undefined ? undefined : { cause: unreadOutput },
			);
		}
		await mira.click("#settingsBtn");
		await mira.waitForSelector("#settingsTitle");
		await mira.click("#holdingsTab");
		await mira.click("#opsCapabilitySetEditText");
		await mira.fill("#opsCapabilitySet", lines.join("\n"));
		await mira.click("#opsCapabilitySetEditControls");
		await mira.click('#opsCapabilitySetForm button[type="submit"]');
		await mira.waitForSelector("#opsCapabilitySetSaved", { timeout: 30_000 });
		await mira.click("#settingsClose");
		await mira.goto(`${url}ops/operator`, { waitUntil: "domcontentloaded" });
		await mira.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
		await mira.waitForSelector("#operatorOpsPanel", { timeout: 60_000 });
		await mira.waitForSelector("#operatorRooms", { timeout: 60_000 });
		await shot(mira, "rooms-operations");
		await mira.goto(url, { waitUntil: "domcontentloaded" });
		await mira.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
		await roomRow.waitFor({ timeout: 60_000 });
	}

	// Share the session: this tab hosts it, and a fresh browser attaches with
	// the capability it prints, seeing the same rooms and the same direct line.
	await mira.click("#settingsBtn");
	await mira.waitForSelector("#settingsTitle");
	await mira.click("#sessionTab");
	await mira.click("#sessionShareAsk");
	await mira.getByRole("button", { name: "Share this session", exact: true }).click();
	await mira.waitForSelector("#sessionShareAsk", { state: "detached", timeout: 60_000 });
	await mira.getByText("This browser is hosting", { exact: true }).waitFor({ timeout: 10_000 });
	await mira.click("#holdingsTab");
	await mira.waitForSelector("#currentSessionCapability", { timeout: 60_000 });
	const sessionCapability = (await mira.textContent("#currentSessionCapability"))?.trim() ?? "";
	if (!sessionCapability.startsWith("ocapn://")) throw new Error(`no session capability: ${sessionCapability}`);
	await mira.click("#settingsClose");

	// A phone-sized window, so the picture says "wherever you go" rather
	// than repeating the desktop capture above it.
	const second = await themedContext(browser, theme, {
		...still,
		viewport: { width: 430, height: 900 },
		deviceScaleFactor: 2,
		isMobile: true,
		hasTouch: true,
	});
	contexts.push(second);
	const attached = await second.newPage();
	await attached.goto(url, { waitUntil: "domcontentloaded" });
	await attached.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	await attached.waitForSelector("#sessionSetup", { timeout: 60_000 });
	await attached.fill("#sessionSetupCapability", sessionCapability);
	await Promise.all([
		attached.waitForNavigation({ waitUntil: "domcontentloaded" }),
		attached.click("#sessionAttach"),
	]);
	await attached.waitForSelector("#boot", { state: "detached", timeout: 60_000 });
	// On a phone the rail is a drawer, so the room is reached through it
	// unless the session already opens on that room.
	// The session remembers which conversation was open, so the phone lands
	// on the room. If it did not, the rail is a drawer behind the top-left
	// button, and the room is a row in it.
	const phoneRoomRow = attached.locator("#roomList li .rname-text", { hasText: new RegExp(`^${room}$`) });
	await phoneRoomRow.waitFor({ state: "attached", timeout: 60_000 });
	const showing = (await attached.locator("#roomName").textContent().catch(() => "")) ?? "";
	if (!showing.includes(room)) {
		await attached.locator("#backBtn:visible, #railToggle:visible").first().click();
		await phoneRoomRow.waitFor({ state: "visible", timeout: 30_000 });
		await phoneRoomRow.click();
	}
	await attached.waitForSelector("#line:not([disabled])", { timeout: 60_000 });
	await attached.locator("#roomName", { hasText: room }).waitFor({ timeout: 60_000 });
	await post(attached, mira, "Same session, from my phone. Every room and the direct line came with it.", true);
	await shot(attached, "rooms-session-attached");
} finally {
	for (const context of contexts.reverse()) await context.close();
	await browser.close();
	await irc.close();
	await reapOwned();
	await Deno.remove(state, { recursive: true }).catch(() => {}); // tolerant: a scratch directory the next run never reads
}
