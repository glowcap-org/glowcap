// The first thing a reader sees, and what the page does before it can show it.
//
// A browser peer has to boot a wasm Host and dial through the relay before any
// of this is a room at all, so most of what is checked here is the waiting: what
// is on screen during it, what is never on screen, and what a page that cannot
// run says instead of nothing.

import type { Browser, Page } from "playwright";
import { fail } from "../support/fail.ts";
import { openDirectoryCardFromSettings } from "./harness.ts";
import { namedRoomRow } from "../support/conversation_row.ts";
import {
	proveActionRowsStayShort,
	proveOpenedPartsFetched,
	provePhoneSettingsTabs,
	proveSelectedTabContrast,
	proveSessionActsLieAsEntries,
} from "./settings_tabs.ts";
import { establishLocalSession } from "../support/session_setup.ts";
import { helpAboutCredit } from "../../lib/text/help_panels.ts";
import { busyToggleKeepsKeyboard } from "./busy_keyboard.ts";
import * as linked from "./linked.ts";
import { proveLockupSurvivesHandoff, proveOpeningWithoutGpu, withoutOpeningGpu } from "./opening_mark.ts";
import { proveConversationArrival, proveOpeningWithoutMotion } from "./opening_motion.ts";
import { watchAttachHandoff } from "./attach_handoff.ts";
import { proveSessionOpenFailure, proveUnavailablePage } from "./opening_failures.ts";
import { proveServerConnection, proveServerOffers } from "./server_selection.ts";
import { proveStaticServerSetup } from "./static_server_setup.ts";
import { establishTestSession, proveSessionOffer } from "./session_establishment.ts";
import * as settingsForms from "./settings_forms.ts";

/** Every part the catalog shows turning: the element, then the mark on it that turns. */
const TURNING_PARTS: readonly (readonly [selector: string, mark: string])[] = [
	["#kitchenBusyButton", "::before"],
	["#kitchenBusyIcon", "::after"],
	[".working-action .button", "::before"],
	[".link-preview-card.loading", "::before"],
	[".dot.reconnecting", ""],
	[".viewer-wait", ""],
];

export async function run(tab: Page, httpPort: number, browser: Browser): Promise<void> {
	// ── The opening screen ───────────────────────────────────────────────
	// The page draws itself, so page.html holds a screen up until it has, and
	// carries an explanation for when it never will. Three things have to hold,
	// and the first of them is the one a reader complained about: the
	// explanation is for a page that cannot run, so a page that can must never
	// lay it out, not on mount, not for a frame before it.
	//
	// Watched from the first frame rather than looked at afterwards. Asking once
	// the page is up would pass on the version that flashed the message and
	// replaced it, which is the whole defect.
	await tab.addInitScript(() => {
		const seen = { explain: 0, wait: 0 };
		(globalThis as unknown as { seenFrames: typeof seen }).seenFrames = seen;
		const laidOut = (sel: string) => (document.querySelector(sel)?.getClientRects().length ?? 0) > 0;
		const sample = () => {
			if (laidOut(".boot-explain")) seen.explain++;
			if (laidOut(".boot-wait")) seen.wait++;
			requestAnimationFrame(sample);
		};
		requestAnimationFrame(sample);
	});
	await withoutOpeningGpu(tab);
	await tab.goto(`http://127.0.0.1:${httpPort}/`);
	// Taken here because this is the only moment the opening lockup exists, and
	// spent on the next screen, which draws the same one.
	const openingLockup = await proveOpeningWithoutGpu(tab);
	await proveLockupSurvivesHandoff(tab, openingLockup);
	await establishTestSession(tab);

	const identifierKeys = await tab.evaluate(() => {
		const of = (id: string) => {
			const el = document.getElementById(id);
			if (!(el instanceof HTMLInputElement)) return null;
			return {
				autocapitalize: el.autocapitalize,
				spellcheck: el.spellcheck,
				translate: el.translate,
				type: el.type,
				managers: ["data-1p-ignore", "data-lpignore", "data-bwignore", "data-form-type"]
					.filter((name) => !el.hasAttribute(name)),
			};
		};
		return { address: of("joinAddressField"), room: of("room"), nick: of("nick") };
	});
	for (const [id, keys] of Object.entries(identifierKeys)) {
		if (keys == null) fail(`#${id} is not on the join card`);
		if (keys.autocapitalize !== "none" && keys.autocapitalize !== "off") {
			fail(`#${id} still auto-capitalizes (${JSON.stringify(keys.autocapitalize)})`);
		}
		if (keys.spellcheck) fail(`#${id} still spellchecks an identifier`);
		if (keys.translate) fail(`#${id} is still offered to page translation`);
	}
	// An address is nothing a password manager fills or keeps.
	const address = identifierKeys.address;
	if (address?.type !== "text") fail(`the address field is a ${address?.type} field, which a browser offers to fill`);
	if (address.managers.length > 0) {
		fail(`the address field does not tell password managers to leave it: ${address.managers}`);
	}
	// The member column stands beside the join card, so its button is there to
	// put it away, and counts nothing while there is no room to count.
	const column = tab.locator("#memberPane");
	const button = tab.locator("#membersToggle");
	const beside = async () => ({ column: await column.isVisible(), button: await button.textContent() });
	const stood = await beside();
	await button.click();
	await column.waitFor({ state: "hidden" });
	const away = await beside();
	await button.click();
	await column.waitFor();
	if (!stood.column || stood.button !== "" || away.column || !(await beside()).column) {
		fail(
			`the members button beside the join card did not hide and show its column, uncounted: ${
				JSON.stringify({ stood, away })
			}`,
		);
	}

	// With no conversation the composer's band still rests at the end of the
	// column it would end, not across the top of the card.
	const band = await tab.evaluate(() =>
		[".stream > .scroll-foot", ".stream"].map((part) =>
			document.querySelector(part)?.getBoundingClientRect().bottom
		)
	);
	if (band[0] == null || band[1] == null || Math.abs(band[0] - band[1]) > 1) {
		fail(`the composer's band stands at ${band[0]} over the join card, not at its column's end ${band[1]}`);
	}

	// The screen is the peer's to end, not the bundle's: it stays up until the
	// session has come back, so by the time it goes the room list behind it is
	// the real one. Ended, it leaves the document entirely.
	await tab.waitForSelector("#boot", { state: "detached", timeout: 60_000 })
		.catch(() => fail("the opening screen never handed the page over"));
	const frames = await tab.evaluate(() =>
		(globalThis as unknown as { seenFrames: { explain: number; wait: number } }).seenFrames
	);
	if (frames.explain > 0) {
		fail(
			`the "needs JavaScript" message was on screen for ${frames.explain} frames of a ` +
				`load that ran fine; a reader sees that as a flash`,
		);
	}
	if (frames.wait === 0) {
		fail("nothing was on screen while the page was opening; the reader waits on a blank");
	}

	await proveOpeningWithoutMotion(browser, httpPort);

	await proveUnavailablePage(browser, httpPort);
	await proveServerConnection(browser, httpPort);
	await proveSessionOffer(browser, httpPort);
	await proveStaticServerSetup(browser, httpPort);
	await proveServerOffers(browser, httpPort);
	await proveSessionOpenFailure(browser, httpPort);

	// The Wasm peer can lose a race with the server building its asset. Hold
	// that asset down past the slow-start mark: the opening screen must carry
	// the newest real failure, keep the half-built interface covered, and then
	// recover by itself when the same URL starts serving the module. This also
	// proves that a rejected Rust application load is not cached forever.
	{
		const delayed = await browser.newContext();
		const recovering = await delayed.newPage();
		let rebuilding = true;
		let attempts = 0;
		let hostRequests = 0;
		recovering.on("request", (request) => {
			if (new URL(request.url()).pathname === "/glowcap_host.wasm") hostRequests++;
		});
		await recovering.route(/\/rooms-[a-f0-9]{64}\.wasm$/, async (route) => {
			attempts++;
			if (rebuilding) {
				await route.fulfill({
					status: 503,
					contentType: "text/plain",
					body: "rooms: application Wasm is still building\n",
				});
				return;
			}
			await route.continue();
		});
		await recovering.goto(`http://127.0.0.1:${httpPort}/`);
		await recovering.waitForSelector(".boot-why", { state: "visible", timeout: 15_000 })
			.catch(() => fail("a slow Wasm runtime left the opening screen saying only that it was opening"));
		const why = (await recovering.locator(".boot-why").textContent())?.trim() ?? "";
		if (why === "") fail("the slow-runtime detail hid the failure it was retrying");
		if (await recovering.locator("#joinBtn").isVisible()) {
			fail("the join interface appeared before its Wasm runtime existed");
		}

		rebuilding = false;
		await recovering.waitForSelector("#sessionSetup", { timeout: 20_000 })
			.catch(() => fail("the page did not recover after its Wasm runtime became available"));
		await recovering.waitForSelector("#boot", { state: "detached", timeout: 60_000 })
			.catch(() => fail("the recovered runtime left the opening screen over the page"));
		if (hostRequests !== 0) fail("session setup opened a TS Host before selecting a live controller");
		const checkHandoff = await watchAttachHandoff(recovering);
		await establishLocalSession(recovering);
		await checkHandoff();
		await recovering.waitForSelector("#joinBtn", { timeout: 20_000 });
		if (attempts < 2) fail("the page never retried the unavailable Wasm runtime");
		await delayed.close();
	}

	// The dialog opens on Session. Connection owns locators and connection paths.
	// It has to be there before join, and a URL that names a transport still
	// wins over whatever this browser last saved. The opening screen has to
	// have left first: it covers the topbar until then.
	await proveOpenedPartsFetched(tab, () => tab.click("#settingsBtn"));
	await tab.waitForFunction(() => {
		const layer = document.querySelector("dialog.modal");
		return layer?.matches(":modal") === true && document.activeElement?.id === "sessionTab";
	}).catch(() => fail("Settings looked modal without becoming the focused native modal"));
	const coverPaint = await tab.evaluate(() => {
		const filt = (style: CSSStyleDeclaration) => {
			if (style.backdropFilter && style.backdropFilter !== "none") return style.backdropFilter;
			return style.getPropertyValue("-webkit-backdrop-filter");
		};
		const back = getComputedStyle(document.querySelector("dialog.modal")!, "::backdrop");
		const cover = getComputedStyle(document.querySelector("#cover")!);
		return {
			blur: [filt(back), filt(cover)],
			dim: [back.backgroundColor, cover.backgroundColor],
		};
	});
	if (coverPaint.blur.some((value) => value === "" || value === "none")) {
		fail("a page cover has no blur");
	}
	if (new Set(coverPaint.blur).size !== 1) {
		fail(`page covers blur differently: ${coverPaint.blur.join(" / ")}`);
	}
	if (new Set(coverPaint.dim).size !== 1) {
		fail(`page covers dim differently: ${coverPaint.dim.join(" / ")}`);
	}
	const coverRgb = coverPaint.dim[0].match(/rgba?\(\s*(\d+)/);
	const coverSrgb = coverPaint.dim[0].match(/color\(\s*srgb\s+([\d.]+)/);
	const red = coverRgb != null ? Number(coverRgb[1]) / 255 : coverSrgb != null ? Number(coverSrgb[1]) : null;
	if (red == null || red > 0.03) {
		fail(`page cover is not darkness (got ${coverPaint.dim[0]})`);
	}
	await tab.click("#connectionTab");
	await tab.waitForFunction(() => {
		const loc = document.getElementById("directoryLocator")?.textContent ?? "";
		return loc.length > 1 && loc !== "…";
	}, { timeout: 15_000 }).catch(() => fail("Locators never showed the room locator"));

	// The card answers whether anyone can message you here, which is the question
	// a granted name raises next. That answer comes from a registration this
	// directory can refuse, and a refusal leaves this window in every roster
	// looking ordinary while nothing can arrive, so the healthy answer is worth
	// pinning: a fact that was never wired up reads exactly like one that is fine.
	const dmFact = () =>
		tab.evaluate(() => {
			const row = [...document.querySelectorAll(".dirfacts dt")]
				.find((term) => term.textContent?.trim() === "Direct messages");
			return row?.nextElementSibling?.textContent?.trim() ?? "(no row)";
		});
	await openDirectoryCardFromSettings(tab);
	const beforeAName = await dmFact();
	if (!beforeAName.includes("no name granted")) {
		fail(`before a name was granted, the card answered ${JSON.stringify(beforeAName)}`);
	}
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#dircardTitle", { state: "detached", timeout: 10_000 });
	// The directory conversation is a detour: the rest of opening still uses the
	// join card, and later `linked` is that card and the rail as one form.
	await tab.click('a[aria-label="The front page"]');
	await tab.waitForFunction(() => location.pathname === "/", undefined, { timeout: 10_000 }).catch(() =>
		fail("leaving the directory conversation did not put the front page back")
	);
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	await tab.click("#connectionTab");

	// A copy has no visible result, because the clipboard is somewhere the page
	// cannot show. So the control answers for it: a tick and a short "Copied"
	// over the field, then both go back to offering. A write the browser refused
	// is a toast above this modal, not a banner in the conversation underneath it.
	await tab.context().grantPermissions(["clipboard-read", "clipboard-write"], {
		origin: `http://127.0.0.1:${httpPort}`,
	});
	// The press lands on the text rather than on the mark in the corner, because
	// the whole field being the control is the point: a locator is shown so it
	// can be taken, so anywhere in it means the one thing it could mean.
	const compact = await tab.evaluate(() =>
		document.getElementById("directoryLocator")?.closest<HTMLElement>(".copy-field")?.dataset.compact !== undefined
	);
	if (!compact) fail("a copyable capability URI expanded instead of using the default truncated field");
	const locatorShown = (await tab.textContent("#directoryLocator"))?.trim() ?? "";
	await tab.click("#directoryLocator");
	await tab.waitForFunction(() => {
		const field = document.getElementById("directoryLocator")?.closest<HTMLElement>(".copy-field");
		const said = field?.querySelector(".copy-said")?.textContent?.trim() ?? "";
		return said !== "" && field?.dataset.copied !== undefined;
	}, { timeout: 5_000 }).catch(() => fail("copying a locator said nothing at all"));
	const onClipboard = await tab.evaluate(() => navigator.clipboard.readText());
	if (onClipboard.trim() !== locatorShown || locatorShown === "") {
		fail(`the copy control put ${JSON.stringify(onClipboard)} on the clipboard, not the locator`);
	}
	// The async clipboard API is what fails on an HTTP hostname that is not
	// localhost. The write still has to land, from inside this modal, using the
	// older command that keeps the user gesture.
	await tab.evaluate(() => {
		Object.defineProperty(navigator.clipboard, "writeText", {
			configurable: true,
			value: () => Promise.reject(new Error("denied")),
		});
	});
	await tab.click("#directoryLocator");
	const stillOnClipboard = await tab.evaluate(() => navigator.clipboard.readText());
	if (stillOnClipboard.trim() !== locatorShown) {
		fail("copying still needed the async clipboard API, so an HTTP host would not copy");
	}
	await tab.waitForFunction(() => {
		const field = document.getElementById("directoryLocator")?.closest<HTMLElement>(".copy-field");
		const said = field?.querySelector(".copy-said")?.textContent?.trim() ?? "";
		return said === "" && field?.dataset.copied === undefined;
	}, { timeout: 6_000 }).catch(() => fail("the copy control stayed said instead of going back to a button"));
	// A write that did not land answers above Settings, and the dismiss control
	// has to take a press while the dialog has the rest of the page inert.
	await tab.evaluate(() => {
		Reflect.set(window, "__roomsExecCommand", document.execCommand.bind(document));
		document.execCommand = () => false;
		Object.defineProperty(navigator.clipboard, "writeText", {
			configurable: true,
			value: () => Promise.reject(new Error("denied")),
		});
	});
	await tab.click("#directoryLocator");
	await tab.waitForFunction(() => {
		const toast = document.querySelector<HTMLElement>("dialog.modal[open] #toasts .toast");
		return toast?.dataset.kind === "failure";
	}, { timeout: 5_000 }).catch(() => fail("a refused copy did not answer above Settings"));
	await tab.locator(".toast-dismiss").press("Enter");
	await tab.locator("button:focus:has(#directoryLocator)").waitFor({ timeout: 5_000 });
	await tab.waitForFunction(() => document.querySelector("#toasts .toast") === null, { timeout: 5_000 })
		.catch(() => fail("dismissing the copy toast left it on screen"));
	await tab.evaluate(() => {
		const original = Reflect.get(window, "__roomsExecCommand");
		if (typeof original === "function") {
			document.execCommand = original as typeof document.execCommand;
		}
	});

	await tab.waitForSelector("#themeToggle");
	await tab.waitForSelector("#notifyToggle");
	await busyToggleKeepsKeyboard(tab);
	await tab.waitForSelector("#helpBtn");
	if (await tab.locator("#helpTab").count() !== 0) {
		fail("Help is still a Settings tab");
	}
	const settingsPressed = await tab.evaluate(() =>
		document.getElementById("settingsBtn")?.getAttribute("aria-pressed")
	);
	if (settingsPressed !== "true") {
		fail("Settings is open but its topbar control is not pressed");
	}
	const helpIdle = await tab.evaluate(() => document.getElementById("helpBtn")?.getAttribute("aria-pressed"));
	if (helpIdle !== "false") {
		fail(`Help is idle but aria-pressed is ${JSON.stringify(helpIdle)}`);
	}
	await tab.click("#helpBtn");
	await tab.waitForSelector("#helpTitle");
	await tab.waitForSelector("#settingsTitle", { state: "hidden" });
	await tab.waitForFunction(() => document.activeElement?.id === "helpClose")
		.catch(() => fail("Help did not give the keyboard to Close"));
	const helpPressed = await tab.evaluate(() => document.getElementById("helpBtn")?.getAttribute("aria-pressed"));
	if (helpPressed !== "true") {
		fail("Help is open but its control is not pressed");
	}
	const settingsStill = await tab.evaluate(() =>
		document.getElementById("settingsBtn")?.getAttribute("aria-pressed")
	);
	if (settingsStill !== "true") {
		fail("Help unpressed the Settings control, as if that session had ended");
	}
	if (await tab.locator("#helpTab").count() !== 0) {
		fail("Help grew a tab after opening");
	}
	// The About tab ends by crediting what Rooms is built with. Each link leaves
	// the page, so it opens beside the room rather than over it.
	const creditHrefs = helpAboutCredit.flatMap((part) => typeof part === "string" ? [] : [part.href]);
	if (creditHrefs.length === 0) fail("the Help credit names no links");
	await tab.waitForSelector("#helpAboutPanel a").catch(() => fail("Help never showed its About tab"));
	const creditLinks = await tab.evaluate(() =>
		[...document.querySelectorAll<HTMLAnchorElement>("#helpAboutPanel a")]
			.map((link) => ({ href: link.getAttribute("href"), target: link.target }))
	);
	for (const href of creditHrefs) {
		const link = creditLinks.find((shown) => shown.href === href);
		if (link === undefined) fail(`Help's About tab does not link ${href}`);
		else if (link.target !== "_blank") fail(`Help's link to ${href} opens over the room`);
	}
	const buildField = 'dialog[aria-labelledby="helpTitle"] .copy-field';
	const buildShown = (await tab.textContent(`${buildField} .copy-field-text`))?.trim() ?? "";
	const buildServed = await tab.evaluate(async () => (await (await fetch("/ui-version")).text()).trim());
	if (buildShown === "" || buildShown !== buildServed) {
		fail(`Help showed build ${JSON.stringify(buildShown)}, not served build ${JSON.stringify(buildServed)}`);
	}
	await tab.click(buildField);
	const buildCopied = await tab.evaluate(() => navigator.clipboard.readText());
	if (buildCopied.trim() !== buildShown) {
		fail(`the build field copied ${JSON.stringify(buildCopied)}, not ${JSON.stringify(buildShown)}`);
	}
	// The word "secret" in the glossary is the quiet door into the parts
	// catalog. The glossary stays the surface; this is Help aimed at the
	// controls rather than the words, in the same dialog. Only the cursor
	// marks the door, so the proof also holds that it is a real press target.
	await tab.click("#helpGlossaryTab");
	await tab.click("#glossarySecret");
	await tab.waitForSelector("#kitchenSink").catch(() =>
		fail("the glossary's secret door did not open the parts catalog")
	);
	const catalog = await tab.evaluate(() => {
		const sink = document.getElementById("kitchenSink");
		return {
			standing: sink?.querySelector(".rwhere-how") != null,
			said: sink?.querySelector(".said") != null,
			longWhy: sink?.querySelector("#kitchenLongSaid") != null,
			toast: sink?.querySelector(".toast") != null,
			crash: sink?.querySelector(".crash") != null,
			// The controls that carry a choice, both of them. A control drawn
			// only where it is used is judged against the panel around it rather
			// than against its siblings, which is how one comes to have a look of
			// its own without anybody deciding it should.
			chosen: ["switch", "checkbox"]
				.filter((control) => sink?.querySelector("." + control) == null),
		};
	});
	if (!catalog.standing || !catalog.said || !catalog.longWhy || !catalog.toast || !catalog.crash) {
		fail("the parts catalog is missing an answer treatment");
	}
	if (catalog.chosen.length > 0) {
		fail(`the parts catalog does not stand ${catalog.chosen.join(" and ")} beside the rest of the controls`);
	}
	await tab.waitForSelector("#kitchenBusyButton[data-busy=true]", { timeout: 5_000 });
	await tab.waitForSelector("#kitchenBusyIcon[data-busy=true]", { timeout: 5_000 });
	const waits = await tab.evaluate(() => {
		const button = document.getElementById("kitchenBusyButton");
		const icon = document.getElementById("kitchenBusyIcon");
		if (button === null || icon === null) return null;
		const buttonMark = getComputedStyle(button, "::before");
		const iconMark = getComputedStyle(icon, "::after");
		return {
			button: button.dataset.busy === "true" && parseFloat(buttonMark.width) > 0,
			icon: icon.dataset.busy === "true" && parseFloat(iconMark.width) > 0,
			iconHidden: getComputedStyle(icon.querySelector("svg")!).visibility === "hidden",
			iconSide: icon.clientWidth,
			iconRing: parseFloat(iconMark.width),
		};
	});
	if (waits === null || !waits.button || !waits.icon || !waits.iconHidden) {
		fail(`a busy control did not replace its idle mark with visible progress: ${JSON.stringify(waits)}`);
	}
	// Every part the catalog shows turning is a square of whole pixels. A box
	// of a fractional size turns about a point beside its drawn center.
	const turns = await tab.evaluate((shown) => {
		const sink = document.getElementById("kitchenSink");
		if (sink === null) return null;
		const parts: { part: string; width: number; height: number }[] = [];
		const seen = new Set<string>();
		for (const el of sink.querySelectorAll("*")) {
			for (const pseudo of ["", "::before", "::after"]) {
				const drawn = getComputedStyle(el, pseudo === "" ? null : pseudo);
				if (drawn.animationName !== "turn" || drawn.display === "none") continue;
				const known = shown.find(([selector, mark]) => mark === pseudo && el.matches(selector));
				if (known !== undefined) seen.add(known.join(""));
				parts.push({
					part: known === undefined
						? `${el.tagName.toLowerCase()}.${el.getAttribute("class")}${pseudo}`
						: known.join(""),
					width: parseFloat(drawn.width),
					height: parseFloat(drawn.height),
				});
			}
		}
		return { parts, missing: shown.map((known) => known.join("")).filter((part) => !seen.has(part)) };
	}, TURNING_PARTS);
	if (turns === null || turns.missing.length > 0) {
		fail(`the parts catalog does not show every part that turns: ${JSON.stringify(turns)}`);
	}
	const wobbling = turns.parts.filter((found) => found.width !== found.height || !Number.isInteger(found.width));
	if (wobbling.length > 0) {
		fail(`a turning part is not a square of whole pixels, so it wobbles as it turns: ${JSON.stringify(wobbling)}`);
	}
	// The ring stands in the middle of an icon button, which is a whole pixel
	// only when the two sides differ by an even number.
	if ((waits.iconSide - waits.iconRing) % 2 !== 0) {
		fail(`a busy icon button's ring sits half a pixel off its center: ${JSON.stringify(waits)}`);
	}
	await tab.click("#kitchenBack");
	await tab.waitForFunction(() => document.getElementById("kitchenSink") === null)
		.catch(() => fail("the catalog's way back did not put the glossary up"));
	// The keyboard's way in: the door is a real button, so Tab reaches it and
	// Enter opens the same catalog the pointer's press does.
	await tab.locator("#glossarySecret").focus();
	await tab.keyboard.press("Enter");
	await tab.waitForSelector("#kitchenSink").catch(() =>
		fail("Enter on the focused secret door did not open the catalog")
	);
	await tab.click("#kitchenBack");
	await tab.waitForFunction(() => document.getElementById("kitchenSink") === null)
		.catch(() => fail("leaving the catalog again did not put the glossary back"));
	await tab.keyboard.press("Escape");
	await tab.waitForFunction(() => {
		const settings = document.getElementById("settingsTitle")?.closest("dialog");
		return settings?.matches(":modal") === true && document.activeElement?.id === "helpBtn";
	}).catch(() => fail("closing Help did not return focus to its opener in Settings"));
	await tab.waitForSelector("#helpTitle", { state: "hidden" });
	const helpAfter = await tab.evaluate(() => document.getElementById("helpBtn")?.getAttribute("aria-pressed"));
	if (helpAfter !== "false") {
		fail("closing Help left its control pressed");
	}
	// Three tabs: Session, Holdings, Connection. The arrows walk them and carry
	// focus with the selection; the ends clamp rather than wrap.
	await tab.click("#connectionTab");
	await tab.waitForSelector("#connectionPanel", { state: "attached" });
	await tab.keyboard.press("ArrowLeft");
	await tab.waitForSelector("#holdingsPanel", { state: "attached" });
	await tab.keyboard.press("ArrowLeft");
	await tab.waitForSelector("#sessionPanel", { state: "attached" });
	await tab.keyboard.press("ArrowLeft");
	await tab.waitForFunction(() =>
		document.activeElement?.id === "sessionTab" &&
		document.getElementById("sessionTab")?.getAttribute("tabindex") === "0" &&
		document.getElementById("connectionTab")?.getAttribute("tabindex") === "-1"
	).catch(() => fail("the Settings tabs did not move selection and focus together"));
	await tab.keyboard.press("ArrowRight");
	await tab.keyboard.press("ArrowRight");
	await tab.waitForSelector("#connectionPanel", { state: "attached" });
	const reachabilityForm = await tab.evaluate(() => {
		const form = document.getElementById("dmSettingsForm");
		const hint = document.getElementById("dmReloadHint");
		const save = document.getElementById("dmSave");
		return {
			ownsHint: hint?.closest("form") === form,
			ownsSave: save?.closest("form") === form,
			historyAbsent:
				document.getElementById("connectionPanel")?.contains(document.getElementById("historyLegend")) ===
					false,
		};
	});
	if (!reachabilityForm.ownsHint || !reachabilityForm.ownsSave || !reachabilityForm.historyAbsent) {
		fail(`the direct-message connection is not a self-contained form: ${JSON.stringify(reachabilityForm)}`);
	}
	// The chosen tab's own word, against the pill under it, in both appearances.
	// That pill is paper with better than a quarter of the accent poured into it,
	// and the ink named for paper sat at 3.71 to 1 on it, under the 4.5 small
	// text needs at this size and weight. Nothing in the stylesheet says so, and
	// the tab bar is only ever on screen with this dialog open, so it is measured
	// here or nowhere.
	await proveSelectedTabContrast(tab);
	await proveSessionActsLieAsEntries(tab);
	await proveActionRowsStayShort(tab);
	const defaultDm = await tab.evaluate(() =>
		(document.querySelector('input[name="dm"]:checked') as HTMLInputElement | null)?.value ?? ""
	);
	if (defaultDm !== "fastest") {
		fail(`Settings opened on ${defaultDm}, not on fastest`);
	}
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#settingsTitle", { state: "hidden" });
	await tab.waitForFunction(() => document.activeElement?.id === "settingsBtn")
		.catch(() => fail("closing Settings did not return focus to its opener"));
	{
		const relayTab = await browser.newPage();
		await relayTab.setViewportSize({ width: 390, height: 720 });
		await relayTab.goto(`http://127.0.0.1:${httpPort}/?dm=relay`);
		await establishLocalSession(relayTab)
			.catch(() => fail("the ?dm=relay tab did not establish its local session"));
		await relayTab.click("#settingsBtn");
		await relayTab.waitForSelector("#settingsTitle");
		await provePhoneSettingsTabs(relayTab);
		await proveSessionActsLieAsEntries(relayTab);
		await relayTab.click("#connectionTab");
		await relayTab.waitForSelector("#serverLegend");
		const relayDm = await relayTab.evaluate(() =>
			(document.querySelector('input[name="dm"]:checked') as HTMLInputElement | null)?.value ?? ""
		);
		if (relayDm !== "relay") {
			fail(`?dm=relay opened Settings on ${relayDm}, not relay`);
		}
		await relayTab.close();
	}
	await settingsForms.run(browser, httpPort);

	await linked.run(tab);

	// Join a room as a real peer: the name goes into the card, and the room
	// into the rail's field, whose Enter submits the card, locator and name
	// included.
	await tab.fill("#nick", "web-alice");
	await tab.fill("#newRoomInput", "lobby");
	await proveConversationArrival(tab, () => tab.press("#newRoomInput", "Enter"));

	// The composer's line input becomes usable once we are in the room.
	await tab.waitForSelector("#line:not([disabled])", { timeout: 60_000 });
	const sendHint = await tab.evaluate(() => {
		const line = document.getElementById("line");
		return line instanceof HTMLTextAreaElement ? line.enterKeyHint : "";
	});
	if (sendHint !== "send") {
		fail(`the composer does not offer a Send key (${JSON.stringify(sendHint)})`);
	}
	const joinGone = await tab.evaluate(() => document.getElementById("joinScreen") === null);
	if (!joinGone) fail("the join card stayed mounted after joining");

	// Send a line; the room echoes it to every member (including us), so it
	// arrives back through the capability stream and renders as a bubble.
	const line = "hello from a browser peer";
	await tab.fill("#line", line);
	await tab.press("#line", "Enter");

	await tab.waitForFunction(
		(text) => [...document.querySelectorAll(".bubble")].some((b) => b.textContent?.includes(text)),
		line,
		{ timeout: 30_000 },
	).catch(() => fail("the sent line never came back from the room over the capability stream"));

	// And once this directory has granted a name, the same row answers the
	// question that name raises. It is a registration this directory can refuse,
	// and a refusal leaves this window in every roster looking ordinary while
	// nothing can arrive, so the healthy answer is worth pinning: a fact nobody
	// wired up reads exactly like one that is fine.
	await tab.click("#settingsBtn");
	await tab.waitForSelector("#settingsTitle");
	// The dialog reopens on whichever panel was last selected, so name the
	// one holding the directory button.
	await tab.click("#connectionTab");
	await openDirectoryCardFromSettings(tab);
	await tab.waitForFunction(
		() => {
			const row = [...document.querySelectorAll(".dirfacts dt")]
				.find((term) => term.textContent?.trim() === "Direct messages");
			return (row?.nextElementSibling?.textContent ?? "").includes("can reach you");
		},
		undefined,
		{ timeout: 30_000 },
	).catch(async () => {
		fail(`with a name granted, the card answers ${JSON.stringify(await dmFact())} about reaching this tab`);
	});
	await tab.keyboard.press("Escape");
	await tab.waitForSelector("#dircardTitle", { state: "detached", timeout: 10_000 });
	await namedRoomRow(tab, "lobby").locator(".room-open").click();
	await tab.waitForSelector("#line:not([disabled])").catch(() =>
		fail("returning from the directory did not put the room back")
	);
}
