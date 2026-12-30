// The published page, with no Rooms server, reaches a directory through a door
// this browser opens by itself, and says which door when it cannot.
//
// A directory with a declared `noise-relay` listener is named by its key, with
// the sealed relay door first. The static page dials that door straight from
// the browser, so the address is reached with no server and no allowed
// origin, the server ask never appears, and the directory's card says the
// route the connection took. When the relay does not answer, the page names
// it: alone, as the refusal on the join card, and beside a door only a Rooms
// server reaches, as the reason the page asks for one. A session another
// browser shares is a relay door too, so the static page attaches to it with
// no server.

import { formatLocatorUri, parseLocator, TRANSPORT_NOISE_RELAY } from "@glowcap/runtime";
import type { Browser, Page } from "playwright";
import { nonEphemeralPort } from "../../../../bindings/ts/test/ports.ts";
import { HINT_RENDEZVOUS_RELAY } from "../support/relay_hint.ts";
import { roomsIdentityDoors, roomsIdentityRoute } from "../support/routes.ts";
import { memberProfileText } from "../../lib/text/conversation.ts";
import { routeRelay } from "../../lib/text/directory.ts";
import { doorUnreachable } from "../../lib/text/failure.ts";
import { serverAskAfterDoor } from "../../lib/text/session.ts";
import { currentSessionAttached } from "../../lib/text/session_settings.ts";
import { stopOwned } from "../support/children.ts";
import { fail } from "../support/fail.ts";
import { ROOT } from "../support/paths.ts";
import { roomLocator } from "../support/rooms_server.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { shareThroughSettings } from "./session_attach.ts";
import { serveStaticExport } from "../support/static_host.ts";
import { spawnWeb, webPort } from "../support/web_front.ts";
import { fillSettled, openDirectoryCard, reachDirectoryOnCard } from "./harness.ts";

/** `at` takes the name of each part as it starts, for the proof's deadline. */
export async function run(browser: Browser, at: (part: string) => void): Promise<void> {
	// Its own front and room, so the only thing the page shares with the server
	// it reaches is the door that server declared.
	const front = spawnWeb({
		args: ["--transport=tcp", "0", "--listen=noise-relay"],
		cwd: ROOT,
		stdout: "piped",
		stderr: "inherit",
	});
	const host = await serveStaticExport();
	const bare = await browser.newContext();
	try {
		at("starting the front with a relay door");
		const port = await webPort(front);
		const address = await roomLocator(port, "the front with a relay door");
		const open = await bare.newPage();
		at("reaching the directory through its relay door");
		await open.goto(`${host.page}/`);
		await establishLocalSession(open);
		await fillSettled(open, "#joinAddressField", address);
		await fillSettled(open, "#nick", "door");
		if (await reachDirectoryOnCard(open, "garden") === "question") {
			await fillSettled(open, "#room", "garden");
			await open.click("#joinBtn");
		}
		await open.waitForSelector("#line:not([disabled])", { timeout: 60_000 })
			.catch(async () =>
				fail(
					"the published page did not reach a directory through its relay door: " +
						JSON.stringify({
							refused: await open.textContent("#joinAddressFieldSaid").catch(() => null),
							asked: await open.locator("#serverAddress").count(),
						}),
				)
			);
		if (await open.locator("#serverAddress").count() !== 0) {
			fail("reaching a directory through a door the browser opens itself asked for a Rooms server");
		}
		// The room's card names its directory, and that directory's card says
		// the route.
		at("opening the directory's card");
		await open.click("#roomAbout");
		await open.click("#convcardDir", { timeout: 10_000 });
		await open.waitForFunction(() => location.pathname.endsWith("/app/directory"), { timeout: 10_000 }).catch(() =>
			fail("the directory named on the room's card did not open that directory")
		);
		at("walking back below the published page's own path");
		await keepsAddresses(open);
		await openDirectoryCard(open);
		await open.waitForFunction(
			(route) => document.getElementById("dirfactRoute")?.textContent === route,
			routeRelay,
			{ timeout: 10_000 },
		).catch(async () =>
			fail(
				`the directory's card did not say it is reached through the relay: ${
					JSON.stringify(await open.textContent(".modal .dirfacts").catch(() => null))
				}`,
			)
		);
		at("re-routing the held directory through its bare relay door");
		await reroutesHeldDirectory(open, host.page, address);
		at("naming a relay door nothing answers at");
		const newcomer = await browser.newPage();
		try {
			await deadDoorsAreNamed(newcomer, host.page, address);
		} finally {
			await newcomer.close();
		}
		at("attaching to a shared session through its relay door");
		await attachesThroughRelayDoor(browser, `http://127.0.0.1:${port}`, host.page);
	} finally {
		await bare.close();
		await host.close();
		await stopOwned(front);
	}
}

/** Where the page stands, below the path the site publishes it at. */
const FRONT = "/rooms/app/";

/** From the directory's page: a member's card stays open with its words over a
 * Back to a directory that is not this page's own. The entry the tab loaded on
 * is the front page, so Back to it asks, and then closes the room. */
async function keepsAddresses(open: Page): Promise<void> {
	const at = (path: string) =>
		open.waitForFunction((to) => location.pathname === to, FRONT + path, { timeout: 10_000 });
	const room = async () => {
		await at("room/garden").catch(async () =>
			fail(`the room stands at ${await open.evaluate(() => location.href)}`)
		);
		await open.waitForFunction(() => document.title.includes("#garden"));
	};
	await open.locator("#roomList").getByText("garden", { exact: true }).click();
	await room();
	await open.locator("#members button", { hasText: "door" }).first().click();
	await open.getByRole("button", { name: memberProfileText.add, exact: true }).click();
	const introduction = open.locator("#roomProfileAbout");
	await introduction.fill("Keeps the gate");
	await open.evaluate(() => history.back());
	await at("directory").catch(() => fail("back to another directory was held over a member's card"));
	if (await introduction.count() === 0 || await introduction.inputValue() !== "Keeps the gate") {
		fail("back to another directory dropped a half-written introduction");
	}
	await introduction.fill("");
	await open.keyboard.press("Escape");
	await introduction.waitFor({ state: "detached" });
	await open.evaluate(() => history.forward());
	await room();
	const loaded = await open.evaluate(() => -(history.state.idx as number));
	await open.click("#roomStanding");
	await open.fill(".standing-why input", "at lunch");
	await open.evaluate((by) => history.go(by), loaded);
	await open.click("#settingsUnsavedDiscard").catch(() => fail("back to the front dropped an away reason unasked"));
	// The router writes the front without its closing slash, a beat after Back.
	await open.waitForFunction((to) => `${location.pathname.replace(/\/$/, "")}/` === to, FRONT, { timeout: 10_000 })
		.catch(async () => fail(`the front stands at ${await open.evaluate(() => location.href)}`));
	await open.waitForSelector("#joinForm", { timeout: 10_000 })
		.catch(() => fail("back to the page the tab loaded on left the room open"));
	await open.evaluate((by) => history.go(-by - 1), loaded);
	await at("directory");
}

/** A session shared from a browser on the front's own page is a relay door
 * keyed to that browser, so the static page attaches to it with no Rooms
 * server and is never asked for one. */
async function attachesThroughRelayDoor(browser: Browser, front: string, page: string): Promise<void> {
	const hosting = await browser.newContext();
	const attaching = await browser.newContext();
	try {
		const host = await hosting.newPage();
		await host.goto(`${front}/`);
		await establishLocalSession(host);
		const link = await shareThroughSettings(host);
		const open = await attaching.newPage();
		await open.goto(`${page}/`);
		await open.waitForSelector("#sessionSetupCapability", { timeout: 60_000 });
		await fillSettled(open, "#sessionSetupCapability", link);
		await open.click("#sessionAttach");
		await open.waitForSelector("#settingsBtn", { timeout: 60_000 }).catch(async () =>
			fail(
				"the published page did not attach to a session shared through a relay door: " +
					JSON.stringify({
						refused: await open.textContent("#sessionSetupCapabilitySaid").catch(() => null),
						asked: await open.locator("#serverAddress").count(),
					}),
			)
		);
		if (await open.locator("#serverAddress").count() !== 0) {
			fail("attaching through a door the browser opens itself asked for a Rooms server");
		}
		await open.click("#settingsBtn");
		await open.click("#sessionTab");
		await open.getByText(currentSessionAttached, { exact: true }).waitFor({ timeout: 10_000 }).catch(() =>
			fail("the attached page's Session tab did not say it is attached")
		);
	} finally {
		await attaching.close();
		await hosting.close();
	}
}

/** The directory is held through the address it was first reached by. Its
 * bare relay door typed on the join card re-routes it through that door
 * alone, so the page reaches it again with no Rooms server asked for. */
async function reroutesHeldDirectory(open: Page, page: string, address: string): Promise<void> {
	const relay = roomsIdentityDoors(parseLocator(address)).find((door) => door.transport === TRANSPORT_NOISE_RELAY);
	if (relay == null) fail(`the front's address did not list a relay door: ${address}`);
	// The page is in the room it reached; the join card is the join route.
	await open.goto(`${page}/join`);
	await open.waitForSelector("#joinAddressField", { timeout: 60_000 }).catch(() =>
		fail("the join card did not come back for a page already in a room")
	);
	await fillSettled(open, "#joinAddressField", formatLocatorUri(relay));
	await fillSettled(open, "#nick", "door");
	if (await reachDirectoryOnCard(open, "garden") === "question") {
		await fillSettled(open, "#room", "garden");
		await open.click("#joinBtn");
	}
	await open.waitForSelector("#line:not([disabled])", { timeout: 60_000 }).catch(async () =>
		fail(
			"re-routing a held directory through its bare relay door did not reach it: " +
				JSON.stringify({
					refused: await open.textContent("#joinAddressFieldSaid").catch(() => null),
					asked: await open.locator("#serverAddress").count(),
				}),
		)
	);
	if (await open.locator("#serverAddress").count() !== 0) {
		fail("re-routing a held directory through a door the browser opens itself asked for a Rooms server");
	}
	// The card this leaves still holds the link that opened it, and the front
	// page keeps its own address over it.
	await open.click(".wordmark-link");
	await open.waitForSelector("#joinForm");
	await open.waitForFunction((front) => `${location.pathname}/` === front, FRONT, { timeout: 10_000 })
		.catch(async () => fail(`the front page link stands at ${await open.evaluate(() => location.href)}`));
	await open.evaluate(() => history.back());
	await open.waitForFunction((room) => location.pathname === room, `${FRONT}room/garden`, { timeout: 10_000 })
		.catch(() => fail("Back from the front page did not return to the room"));
	// Operations opened by its address stays there while the room is restored
	// behind it.
	await open.goto(`${page}/ops`);
	const garden = open.locator("#roomList").getByText("garden", { exact: true });
	await garden.waitFor({ timeout: 60_000 });
	await open.waitForFunction(() => document.title.includes("#garden"), undefined, { timeout: 60_000 }).catch(
		() => {},
	);
	await open.waitForTimeout(500);
	const operations = await open.evaluate(() => location.pathname);
	if (!operations.startsWith(`${FRONT}ops`)) fail(`Operations opened by its address stands at ${operations}`);
	await garden.click();
	await open.waitForFunction((room) => location.pathname === room, `${FRONT}room/garden`, { timeout: 10_000 })
		.catch(() => fail("a room pressed over Operations did not open"));
}

/** The same directory's address with its relay door moved to a port nothing
 * listens on: alone, the join card names the relay, and beside the TCP door,
 * the page asks for a Rooms server and says the relay is why. */
async function deadDoorsAreNamed(open: Page, page: string, address: string): Promise<void> {
	const route = parseLocator(address);
	const doors = roomsIdentityDoors(route);
	const relay = doors.find((door) => door.transport === TRANSPORT_NOISE_RELAY);
	const other = doors.find((door) => door.transport !== TRANSPORT_NOISE_RELAY);
	if (relay == null || other == null) fail(`the front's address did not list a relay door and another: ${address}`);
	const silent = `127.0.0.1:${nonEphemeralPort()}`;
	const dead = formatLocatorUri({ ...relay, hints: new Map([[HINT_RENDEZVOUS_RELAY, `ws://${silent}/relay`]]) });
	const said = doorUnreachable("directory", silent, "");
	await open.goto(`${page}/`);
	await establishLocalSession(open);
	await fillSettled(open, "#nick", "door");
	// The relay door alone: the refusal stays on the card and names the relay.
	await fillSettled(open, "#joinAddressField", dead);
	await open.click("#joinBtn");
	await open.waitForFunction(
		(said) => (document.getElementById("joinAddressFieldSaid")?.textContent ?? "").startsWith(said),
		said,
		{ timeout: 30_000 },
	).catch(async () =>
		fail(
			"a relay door nothing answers at was not named on the join card: " +
				JSON.stringify(await open.textContent("#joinAddressFieldSaid").catch(() => null)),
		)
	);
	if (await open.locator("#serverAddress").count() !== 0) {
		fail("an address with only a door this browser opens itself asked for a Rooms server");
	}
	// The relay door beside the TCP door: the page asks for a server, and the
	// ask says the relay did not answer.
	const mixed = roomsIdentityRoute(route.designator, [dead, formatLocatorUri(other)]);
	if (mixed == null) fail("a relay door and a TCP door did not make an identity route");
	await fillSettled(open, "#joinAddressField", formatLocatorUri(mixed));
	await open.click("#joinBtn");
	const lead = open.locator('dialog[aria-labelledby="serverAskTitle"] .lead');
	await lead.waitFor({ state: "visible", timeout: 30_000 }).catch(async () =>
		fail(
			"an address with a door only a server reaches did not ask for one: " +
				JSON.stringify(await open.textContent("#joinAddressFieldSaid").catch(() => null)),
		)
	);
	// The dial reports whichever door failed last, so the break's own words
	// may or may not ride along; the relay and the way in are said either way.
	const asked = (await lead.textContent()) ?? "";
	if (!asked.startsWith(said) || !asked.endsWith(serverAskAfterDoor("").trim())) {
		fail(`the ask did not say the relay is why: ${JSON.stringify(asked)}`);
	}
}
