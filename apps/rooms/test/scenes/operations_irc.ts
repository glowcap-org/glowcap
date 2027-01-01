// The IRC gateway scene of the Operations proof, end to end at the UI.
//
// Its toggle takes the capability, the pane retains a zero-channel connection,
// then leases a channel from it (a dead endpoint is fine, joining registers
// the room and the connection retries behind it). The bridged room stands in the rail's namespace with an IRC
// badge, the room card carries the bridge's facts and the reader's own IRC
// identity form, the held gateway exposes the room-level unbridge, and
// parting takes it all down. The capability is dropped again at the end so
// the surrounding scenes keep their held-capability counts.

import type { Page } from "playwright";
import { composerLink } from "../../lib/text/controls.ts";
import { cannotSendOffBridge } from "../../lib/text/conversation.ts";
import { gatewayOpened } from "../../lib/text/gateway.ts";
import { fail } from "../support/fail.ts";
import { removeCapability, takeCapability } from "./capability_set.ts";
import { namedRoomRow } from "../support/conversation_row.ts";

export async function runIrcScene(tab: Page, ircSwiss: string): Promise<void> {
	await takeCapability(tab, "#opsIrcToggle", ircSwiss);
	await tab.waitForSelector("#opsBtn", { timeout: 15_000 });
	await tab.click("#opsBtn");
	await tab.waitForFunction(() => location.pathname === "/ops/irc");
	// A restored active room changes behind this surface during startup. That
	// background selection must not overwrite an explicit Operations address.
	await tab.reload();
	await tab.waitForSelector("#gatewayConnectionsTitle", { timeout: 60_000 });
	if (!new URL(tab.url()).pathname.endsWith("/ops/irc")) {
		fail(`restoring the active room replaced the IRC Operations deep link with ${tab.url()}`);
	}
	if (await tab.$("#opsNav") !== null) fail("one held capability still drew pane navigation");
	await tab.waitForSelector("#gatewayConnectionsTitle");
	await tab.fill("#gatewayConnection-name", "deadnet");
	await tab.fill("#gatewayConnection-host", "127.0.0.1");
	await tab.fill("#gatewayConnection-port", "1");
	await tab.fill("#gatewayConnection-nick", "proofbot");
	await tab.fill("#gatewayConnection-realname", "Rooms proof bridge bot; admin: fixture-admin");
	await tab.click("#gatewayConnection-tls");
	await tab.click("#gatewayConnectionAct-open");
	const connection = tab.locator('.irc-connection[data-network="deadnet"]');
	await connection.waitFor({ timeout: 10_000 });
	// The TLS toggle is an answer, not only disclosure: turning it off must reach
	// the gateway, so this cleartext connection reports itself cleartext.
	if (!(await connection.textContent())?.includes("cleartext")) {
		fail("the connection did not carry the TLS toggle's off state to the gateway");
	}
	if (!(await connection.textContent())?.includes("Rooms proof bridge bot; admin: fixture-admin")) {
		fail("the connection did not retain the public bot real name");
	}
	if (!(await connection.textContent())?.includes("No channels")) {
		fail("an opened IRC connection did not exist independently of a channel");
	}
	// The form says what it opened, whatever the gateway calls its nouns.
	const saved = gatewayOpened("\u0000", "\u0000").split("\u0000").at(-1) ?? "";
	await tab.getByText(saved).waitFor({ timeout: 10_000 });
	await connection.locator('.irc-channel-add input[type="text"]').fill("nowhere");
	await connection.getByLabel("The channel's operators permit this bridge").check();
	await connection.locator('.irc-channel-add button:has-text("Join")').click();
	await connection.locator('.irc-channel-list li:has-text("#nowhere")').waitFor({ timeout: 10_000 });
	await connection.locator(':scope > .said:has-text("Connection refused")').waitFor({ timeout: 10_000 })
		.catch(async () =>
			fail(`the connection card did not surface its IRC registration failure: ${await connection.textContent()}`)
		);
	// Entered through the ordinary rail field, the bridged room stands as a
	// room with an IRC badge. Its second line remains directory context, the
	// same as every other room on that directory.
	await tab.click("#newRoomBtn");
	// Operations has no selected conversation. Its rail names the first held
	// directory, which can be foreign; explicitly choose the gateway's home.
	await tab.click("#newRoomElsewhere");
	await tab.waitForSelector("#joinAddressField");
	await tab.fill("#joinAddressField", "");
	await tab.fill("#newRoomInput", "deadnet");
	await tab.waitForSelector('#newRoomOffers .complete-row:has-text("deadnet/#nowhere")', { timeout: 10_000 })
		.catch(() => fail("the rail field does not offer the bridged channel's name"));
	await tab.click('#newRoomOffers .complete-row:has-text("deadnet/#nowhere")');
	await tab.press("#newRoomInput", "Enter");
	const bridgedRow = namedRoomRow(tab, "deadnet/#nowhere");
	// The rail chip wears the bridge's own badge word, which for this IRC
	// fixture is "IRC"; a second bridge would put its own badge here.
	if ((await bridgedRow.locator(".bridge-chip").textContent()) !== "IRC") {
		fail("the bridged room's primary rail line carries no bridge badge");
	}
	if (await bridgedRow.locator(".rwhere-bridge").count() !== 0) {
		fail("the bridged room used its directory subtitle for IRC connection details");
	}
	await bridgedRow.hover();
	await bridgedRow.locator(".room-leave").click();
	await bridgedRow.waitFor({ state: "detached", timeout: 10_000 })
		.catch(() => fail("the bridged room could not be left"));
	// Leaving the room stood us back at the front page; the Operations
	// control lives in the Settings head, so it opens through it.
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#opsBtn");
	await connection.locator('.irc-channel-list li:has-text("#nowhere")').waitFor({ timeout: 10_000 });
	// The row's own door: Open enters the room and stands the reader in it, once
	// it has asked about a channel half typed beside it.
	const channel = connection.locator('.irc-channel-add input[type="text"]');
	const door = connection.locator('.irc-channel-list li:has-text("#nowhere") button:has-text("Open room")');
	await channel.fill("#half");
	await door.click();
	await tab.click("#settingsUnsavedKeep", { timeout: 10_000 })
		.catch(() => fail("Open room did not ask over a half-typed channel"));
	if (await channel.inputValue() !== "#half") fail("staying lost the half-typed channel");
	await channel.fill("");
	await door.click();
	await tab.waitForFunction(() => decodeURIComponent(location.pathname) === "/room/deadnet/#nowhere", undefined, {
		timeout: 10_000,
	});
	await namedRoomRow(tab, "deadnet/#nowhere", true).waitFor({ timeout: 10_000 })
		.catch(() => fail("Open on the bridged row did not stand the reader in the room"));
	// Opening it watches. Only a member who joined has an IRC identity.
	await tab.click("#roomReconnect");
	await tab.click("#roomAbout");
	const about = (await tab.textContent("#convcardAboutPanel")) ?? "";
	if (!about.includes("Bridged via 127.0.0.1:1")) {
		fail(`the room About facts omitted its IRC endpoint: ${JSON.stringify(about)}`);
	}
	await tab.waitForSelector('#convcardTabs[data-count="4"]', { timeout: 10_000 }).catch(async () => {
		const tabs = await tab.locator("#convcardTabs .tab").allTextContents();
		const members = (await tab.locator("#members").textContent()) ?? "";
		fail(
			`the bridged room did not reconcile its four real detail choices: tabs=${JSON.stringify(tabs)} ` +
				`members=${JSON.stringify(members)}`,
		);
	});
	await tab.click("#convcardCapabilitiesTab");
	if (await tab.locator("#convcardManagerTake").count() !== 0) {
		fail("the IRC bridge exposed a room-manager form it cannot satisfy");
	}
	const bridgeAuthority = (await tab.locator('[aria-label="Room links"]').textContent()) ?? "";
	if (!bridgeAuthority.includes("IRC bridge owns entry and moderator authority")) {
		fail(`the bridge capability surface did not name its source authority: ${bridgeAuthority}`);
	}
	await tab.getByRole("button", { name: "Save room link" }).click();
	await tab.waitForSelector("#convcardRoomLink");
	await tab.click("#convcardAboutTab");
	const priorViewport = tab.viewportSize();
	await tab.setViewportSize({ width: 390, height: 720 });
	const phoneTabs = await tab.evaluate(() => {
		const tabs = [...document.querySelectorAll<HTMLElement>("#convcardTabs .tab")];
		return {
			rows: new Set(tabs.map((item) => Math.round(item.getBoundingClientRect().top))).size,
			labels: tabs.map((item) => ({
				text: item.textContent?.trim() ?? "",
				left: Number.parseFloat(getComputedStyle(item).paddingLeft),
				right: Number.parseFloat(getComputedStyle(item).paddingRight),
			})),
		};
	});
	if (
		phoneTabs.rows !== 2 ||
		phoneTabs.labels.some((item) =>
			(item.text === "Links" || item.text === "Moderation") && (item.left < 10 || item.right < 10)
		)
	) fail(`the phone-sized room tabs were squeezed instead of composed as two rows: ${JSON.stringify(phoneTabs)}`);
	if (priorViewport != null) await tab.setViewportSize(priorViewport);
	// The identity tab wears the bridge's own badge, not a hardcoded "IRC", so
	// it is reached by its stable dom id rather than by a label.
	await tab.click("#convcardBridgeTab");
	await tab.waitForSelector("#convcardBridgeState");
	const ircState = (await tab.textContent("#convcardBridgeState")) ?? "";
	if (!ircState.includes("deadnet") || !ircState.includes("127.0.0.1:1")) {
		fail(`the IRC state fact omitted the bridge endpoint: ${JSON.stringify(ircState)}`);
	}
	await tab.click("#convcardModerationTab");
	await tab.waitForSelector("#convcardUnbridgeHint").catch(() =>
		fail("a held IRC gateway capability exposed no room-level unbridge operation")
	);
	await tab.click("#convcardAboutTab");
	await tab.click("#convcardWatch", { timeout: 10_000 })
		.catch(() => fail("a joined IRC room did not offer to watch it instead"));
	await tab.waitForSelector("#convcardWatch", { state: "detached" });
	await tab.click("#convcardClose");
	await tab.click("#roomReconnect");
	// Joining the room puts nobody on IRC. The message box says so, and its
	// button opens the form that links them.
	await saysUnlinked(tab, "a member who never asked for IRC was not shown as off it");
	await tab.getByRole("button", { name: composerLink("IRC") }).click();
	await tab.click("#convcardBridgeAct-link");
	await tab.locator("#convcardBridgePanel").getByText("Connection refused").waitFor({ timeout: 10_000 })
		.catch(async () =>
			fail(`a link that failed did not say why: ${await tab.locator("#convcardBridgePanel").textContent()}`)
		);
	const unlinked = (await tab.textContent("#convcardBridgeState")) ?? "";
	if (!unlinked.includes("Rooms only")) fail(`a link that failed left the member elsewhere: ${unlinked}`);
	// The bridge declares its form for the state it is in: over cleartext it
	// refuses a SASL password, so the registered-account half is absent rather
	// than offered and refused after the fact. It says why, rather than leaving a
	// reader hunting for a login that was silently withheld. The nick field it
	// does offer is present and editable.
	if (await tab.locator("#convcardBridge-registered").count() !== 0) {
		fail("a cleartext bridge offered a registered-account login it would refuse");
	}
	const cleartextState = (await tab.textContent("#convcardBridgeState")) ?? "";
	if (!cleartextState.includes("needs an encrypted connection")) {
		fail(`the cleartext identity form did not explain the missing login: ${JSON.stringify(cleartextState)}`);
	}
	await tab.waitForSelector("#convcardBridge-nick").catch(() =>
		fail("the declared cleartext identity form drew no nick field")
	);
	// Retire the bridge through the room's own Moderation surface. The IRC
	// gateway remains the authority, but its holder should not have to leave the
	// room context to exercise the exact bridge capability already held.
	await tab.click("#convcardModerationTab");
	await tab.click('button:has-text("Unbridge from IRC")');
	await tab.click("#convcardUnbridgeConfirm");
	await tab.waitForSelector("#convcardModerationTab", { state: "detached", timeout: 10_000 })
		.catch(() => fail("room-level unbridge did not retire its moderation operation"));
	await tab.waitForFunction(
		() => {
			const input = document.querySelector<HTMLTextAreaElement>("#line");
			return input?.matches("[data-sendable] #line") === false &&
				document.getElementById("composerAvailability")?.textContent?.includes("parted");
		},
		undefined,
		{ timeout: 10_000 },
	).catch(async () => {
		const composer = await tab.locator("#line").evaluate((input: HTMLTextAreaElement) => ({
			sendable: input.matches("[data-sendable] #line"),
			value: input.value,
		}));
		const availability = (await tab.locator("#composerAvailability").textContent()) ?? "";
		const row = await namedRoomRow(tab, "deadnet/#nowhere", true).getAttribute("class");
		fail(
			`a parted IRC bridge left its retired room composer writable: composer=${JSON.stringify(composer)} ` +
				`availability=${JSON.stringify(availability)} row=${JSON.stringify(row)}`,
		);
	});
	await tab.click("#convcardClose");
	await tab.waitForSelector("#convcardTitle", { state: "detached" });
	const reopenedRow = namedRoomRow(tab, "deadnet/#nowhere");
	await reopenedRow.hover();
	await reopenedRow.locator(".room-leave").click();
	await reopenedRow.waitFor({ state: "detached", timeout: 10_000 });
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#opsBtn");
	await connection.locator('.irc-channel-list li:has-text("#nowhere")').waitFor({
		state: "detached",
		timeout: 10_000,
	})
		.catch(() => fail("room-level unbridge did not retire the gateway channel lease"));
	if (!(await connection.textContent())?.includes("No channels")) {
		fail("parting the last channel also discarded its retained connection");
	}
	await connection.getByRole("button", { name: "Close connection…" }).click();
	await connection.getByRole("button", { name: "Close connection", exact: true }).click();
	await connection.waitFor({ state: "detached", timeout: 10_000 })
		.catch(() => fail("the operator could not close a zero-channel IRC connection"));

	// A fresh connection and channel are a fresh publication generation. The
	// retired room above must not poison this one merely because its name is the
	// same.
	await tab.fill("#gatewayConnection-name", "deadnet");
	await tab.fill("#gatewayConnection-host", "127.0.0.1");
	await tab.fill("#gatewayConnection-port", "1");
	await tab.fill("#gatewayConnection-nick", "proofbot");
	await tab.fill("#gatewayConnection-realname", "Rooms proof bridge bot; admin: fixture-admin");
	// This time leave TLS on. A checked TLS box has to reach the gateway, or a
	// registered account is refused and its per-member login never appears, the
	// exact break a reader hit with the box selected.
	await tab.click("#gatewayConnectionAct-open");
	await connection.waitFor({ timeout: 10_000 });
	if (!(await connection.textContent())?.includes("TLS")) {
		fail("a TLS connection reported itself cleartext; the TLS toggle's on state was lost");
	}
	await connection.locator('.irc-channel-add input[type="text"]').fill("#nowhere");
	await connection.getByLabel("The channel's operators permit this bridge").check();
	await connection.locator('.irc-channel-add button:has-text("Join")').click();
	const replacement = connection.locator('.irc-channel-list li:has-text("#nowhere")');
	await replacement.waitFor({ timeout: 10_000 });
	await replacement.getByRole("button", { name: "Part…" }).click();
	await replacement.getByRole("button", { name: "Part channel" }).waitFor();
	await replacement.getByRole("button", { name: "Keep channel" }).click();
	await replacement.getByRole("button", { name: "Open room" }).click();
	await tab.click("#roomReconnect");
	await tab.getByRole("button", { name: composerLink("IRC") }).click({ timeout: 10_000 })
		.catch(() => fail("a recreated IRC bridge inherited the retired room's ended membership"));
	// Over TLS the per-member registered-account login is offered: the half a
	// cleartext connection withholds and explains.
	await tab.waitForSelector("#convcardBridge-registered", { timeout: 10_000 })
		.catch(() => fail("a TLS connection did not offer the per-member registered-account login"));
	await tab.click("#convcardClose");
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#opsBtn");
	await connection.getByRole("button", { name: "Close connection…" }).click();
	await connection.getByRole("button", { name: "Close connection", exact: true }).click();
	await connection.waitFor({ state: "detached", timeout: 10_000 });
	await linksAndStops(tab);
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#holdingsTab");
	await tab.waitForSelector("#holdingsPanel", { state: "attached" });
	await removeCapability(tab, "#opsIrcToggle");
}

/** A member off IRC reads the room, and the message box says so. */
async function saysUnlinked(tab: Page, otherwise: string): Promise<void> {
	await tab.waitForFunction(
		(said) =>
			document.querySelector<HTMLTextAreaElement>("#line")?.matches("[data-sendable] #line") === false &&
			document.getElementById("composerAvailability")?.textContent?.includes(said),
		cannotSendOffBridge("IRC"),
	).catch(() => fail(otherwise));
}

/** Answer one connection to a small IRC server, which lets every nick in but
 * "patient", whom it never answers. */
async function answerIrc(conn: Deno.Conn): Promise<void> {
	const say = async (line: string) => void await conn.write(new TextEncoder().encode(`${line}\r\n`));
	let nick = "";
	let rest = "";
	for await (const part of conn.readable.pipeThrough(new TextDecoderStream())) {
		const lines = (rest + part).split("\r\n");
		rest = lines.pop() ?? "";
		for (const line of lines) {
			const [command, first = ""] = line.split(" ");
			if (command === "NICK") nick = first.replace(/^:/, "");
			else if (nick === "patient") continue;
			else if (command === "USER") await say(`:server 001 ${nick} :welcome`);
			else if (command === "JOIN") {
				await say(`:${nick}!u@host JOIN ${first}`);
				await say(`:server 366 ${nick} ${first} :end`);
			} else if (command === "PING") await say(`:server PONG server ${first}`);
		}
	}
}

/** A member stops a link IRC never answers, makes one it does, and takes
 * themself off again. Joining the room does none of it for them. */
async function linksAndStops(tab: Page): Promise<void> {
	const irc = Deno.listen({ hostname: "127.0.0.1", port: 0 });
	const answering: Promise<void>[] = [];
	const taking = (async () => {
		// A connection the page's server drops ends its answers.
		for await (const conn of irc) answering.push(answerIrc(conn).catch(() => {}));
	})();
	await tab.fill("#gatewayConnection-name", "hushnet");
	await tab.fill("#gatewayConnection-host", "127.0.0.1");
	await tab.fill("#gatewayConnection-port", String(irc.addr.port));
	await tab.fill("#gatewayConnection-nick", "proofbot");
	await tab.fill("#gatewayConnection-realname", "Rooms proof bridge bot; admin: fixture-admin");
	await tab.click("#gatewayConnection-tls");
	await tab.click("#gatewayConnectionAct-open");
	const connection = tab.locator('.irc-connection[data-network="hushnet"]');
	await connection.locator('.irc-channel-add input[type="text"]').fill("#quiet");
	await connection.getByLabel("The channel's operators permit this bridge").check();
	await connection.locator('.irc-channel-add button:has-text("Join")').click();
	const channel = connection.locator('.irc-channel-list li:has-text("#quiet")');
	await channel.getByRole("button", { name: "Open room" }).click();
	await tab.waitForFunction(() => decodeURIComponent(location.pathname) === "/room/hushnet/#quiet");
	await tab.click("#roomReconnect");
	await tab.click("#roomAbout");
	await tab.click("#convcardBridgeTab");
	const off = () =>
		tab.waitForFunction(() =>
			document.getElementById("convcardBridgeState")?.textContent?.includes("Rooms only. ") === true &&
			document.querySelector("#convcardBridgePanel form")?.getAttribute("aria-busy") === "false"
		);
	await off().catch(() => fail("joining the room began an IRC link nobody asked for"));
	await tab.fill("#convcardBridge-nick", "patient");
	await tab.click("#convcardBridgeAct-link");
	const stop = tab.locator("#convcardBridgeStop:enabled");
	await stop.waitFor({ timeout: 10_000 }).catch(() => fail("a link under way offered no way to stop it"));
	if (await tab.locator("#convcardBridgePanel form .actions > button:disabled").count() !== 0) {
		fail("a link under way left a disabled button beside its own");
	}
	await stop.click();
	await off().catch(() => fail("stopping a link did not give the form back"));
	if (await tab.inputValue("#convcardBridge-nick") !== "patient") fail("stopping a link lost the typed nick");
	await tab.fill("#convcardBridge-nick", "prompt");
	await tab.click("#convcardBridgeAct-link");
	await tab.waitForFunction(() =>
		document.getElementById("convcardBridgeState")?.textContent?.includes("are linked as <prompt>") === true &&
		document.querySelector("#convcardBridgePanel form")?.getAttribute("aria-busy") === "false"
	).catch(() => fail("a link IRC answered was not shown as made"));
	await tab.click("#convcardClose");
	await tab.waitForFunction(() =>
		document.querySelector<HTMLTextAreaElement>("#line")?.matches("[data-sendable] #line") === true
	)
		.catch(() => fail("a member on IRC was not offered the message box"));
	const own = tab.locator('#members li[data-network="rooms-linked"]');
	const said = (await own.textContent({ timeout: 10_000 })) ?? "";
	if (!said.includes("LINKED") || !said.includes("hushnet")) {
		fail(`the linked member row did not say its relationship: ${JSON.stringify(said)}`);
	}
	// The badge the bridge declares labels this control, so it reads as the
	// service rather than as a hardcoded "IRC".
	await own.getByRole("button", { name: "Manage your IRC identity" }).click();
	await tab.waitForSelector("#convcardBridgePanel")
		.catch(() => fail("the reader's member row did not open the bridge identity panel"));
	if ((await tab.getAttribute("#convcardBridgeTab", "aria-selected")) !== "true") {
		fail("the member row opened room details somewhere other than the bridge identity tab");
	}
	// Disconnect takes a member off IRC, so the bridge marks it a confirmed act:
	// the press opens a second step.
	await tab.click("#convcardBridgeAct-disconnect");
	await tab.locator("#convcardBridgeConfirm-disconnect").waitFor({ state: "visible", timeout: 10_000 })
		.catch(() => fail("the destructive disconnect acted without a confirmation step"));
	await tab.click("#convcardBridgeConfirm-disconnect");
	await off().catch(() => fail("disconnecting IRC did not leave the membership visibly Rooms-only"));
	await tab.click("#convcardClose");
	await saysUnlinked(tab, "a member off IRC was offered a message box that IRC would refuse");
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#opsBtn");
	await connection.getByRole("button", { name: "Close connection…" }).click();
	await connection.getByRole("button", { name: "Close connection", exact: true }).click();
	await connection.waitFor({ state: "detached", timeout: 10_000 });
	irc.close();
	await taking;
	await Promise.all(answering);
}
