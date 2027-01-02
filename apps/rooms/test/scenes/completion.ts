// Completing what a reader is part way through typing.
//
// Four things complete, members, rooms, emoji, commands, and each draws from a
// different source that has to be live at the moment the reader asks. What is
// checked is that the list is the room's answer rather than a cached guess.
//
// Naming a room in the rail completes too, in rail_completion.ts.

import type { Page } from "playwright";
import { Buffer } from "node:buffer";
import { fail } from "../support/fail.ts";
import { bubbleInkContrast, openLineMenu } from "./harness.ts";
import { inkContrast } from "../support/ink_contrast.ts";
import * as railCompletion from "./rail_completion.ts";

export async function run(tab: Page, second: Page): Promise<void> {
	// ── The writing help by keyboard ─────────────────────────────────────
	// The way to the writing help is a word in the hint under an empty field,
	// and Tab reaches it from the composer's last control, so focus never
	// falls off the page between the composer and what follows it.
	await tab.fill("#line", "");
	await tab.focus("#emojiBtn");
	await tab.keyboard.press("Tab");
	const helped = await tab.evaluate(() => document.activeElement?.id ?? "");
	if (helped !== "composerFormatting") {
		fail(`Tab from the composer's last control reached "${helped}", not the way to the writing help`);
	}
	// The tray stays mounted while typing. A pick replaces the selection
	// in the latest draft and returns the caret after the whole glyph.
	await tab.fill("#line", "one two three");
	await tab.locator("#line").evaluate((field: HTMLTextAreaElement) => field.setSelectionRange(4, 7));
	await tab.click("#emojiBtn");
	const glyph = tab.locator("#emojiPop button").first();
	const symbol = await glyph.innerText();
	await glyph.click();
	const picked = await tab.locator("#line").evaluate((field: HTMLTextAreaElement) => ({
		text: field.value,
		start: field.selectionStart,
		end: field.selectionEnd,
	}));
	if (picked.text !== `one ${symbol} three` || picked.start !== 4 + symbol.length || picked.end !== picked.start) {
		fail(`the emoji tray replaced the wrong selection: ${JSON.stringify(picked)}`);
	}
	await tab.fill("#line", "");
	// ── Inline completion ────────────────────────────────────────────────
	// `@` plus a prefix raises the list with the roster's match; Enter accepts
	// into the draft instead of sending, which is the regression this guards:
	// with the list open, Enter belongs to the completion.
	await tab.click("#line");
	await tab.type("#line", "@bart");
	await tab.waitForSelector("#completePop [role=option]", { timeout: 10_000 })
		.catch(async () => {
			const saw = await tab.evaluate(() => ({
				draft: (document.getElementById("line") as HTMLTextAreaElement | null)?.value ?? "",
				pop: document.getElementById("completePop")?.innerHTML ?? "(no pop)",
				members: [...document.querySelectorAll("#members li")].map((li) => (li.textContent ?? "").slice(0, 40)),
				room: document.getElementById("roomName")?.textContent ?? "",
				rail: [...document.querySelectorAll("#roomList li .rname")].map((n) => n.textContent ?? ""),
				log: [...document.querySelectorAll("#log .sys")].map((s) => (s.textContent ?? "").slice(0, 80)).slice(
					-6,
				),
				address: location.pathname + location.search + location.hash,
			}));
			fail(`typing @bart never raised the completion list; the page held ${JSON.stringify(saw)}`);
		});
	const popupArrival = await tab.locator("#completePop").evaluate((popup) => getComputedStyle(popup).animationName);
	if (popupArrival !== "rise-in") fail("the completion list needs a fade and rise when it appears");
	await tab.press("#line", "Enter");
	const completed = await tab.inputValue("#line");
	if (completed !== "@bartholomew-longname ") {
		const saw = await tab.evaluate(() => ({
			pop: document.getElementById("completePop")?.innerHTML ?? "(no pop)",
			members: [...document.querySelectorAll("#members li")].map((li) => (li.textContent ?? "").slice(0, 40)),
			log: [...document.querySelectorAll("#log .sys")].map((s) => (s.textContent ?? "").slice(0, 60)).slice(-4),
		}));
		fail(`completion left the draft as ${JSON.stringify(completed)}; the page held ${JSON.stringify(saw)}`);
	}
	// Completion starts on the first useful emoji character; waiting for two or
	// more makes a fast typist outrun a discoverability feature.
	await tab.type("#line", ":r");
	await tab.waitForSelector("#completePop [role=option]", { timeout: 10_000 })
		.catch(() => fail("typing :r never raised the emoji list"));
	await tab.type("#line", "ocke");
	await tab.press("#line", "Enter");
	const withEmoji = await tab.inputValue("#line");
	if (!withEmoji.endsWith("🚀")) {
		fail(`emoji completion left the draft as ${JSON.stringify(withEmoji)}`);
	}
	await tab.fill("#line", "");

	// Commands are discoverable before the reader already knows their spelling.
	// The accepted command then rides the ordinary message protocol, and every
	// client renders it as an action rather than a literal slash-prefixed line.
	await tab.type("#line", "/");
	// Braced so these names belong to this check rather than to the whole file.
	// This module is one long scope, and separate additions to it have
	// collided with a name a hundred lines away.
	{
		const labels = await tab.locator("#completePop [role=option]").allTextContents();
		if (labels.length === 0) fail("typing / offered no commands at all");
		// Every one says what it does, so the list teaches rather than expecting a
		// reader to already know the vocabulary. Counted as rows that carry the
		// half saying so, and read as a sentence for software that has only the
		// text: the space between a name and its summary is drawn by the layout,
		// and a layout says nothing to a screen reader.
		const said = await tab.evaluate(() =>
			[...document.querySelectorAll("#completePop [role=option]")].map((row) => ({
				name: row.querySelector(".complete-label")?.textContent ?? "",
				hint: row.querySelector(".complete-hint")?.textContent ?? "",
				spoken: row.getAttribute("aria-label") ?? "",
			}))
		);
		// It belongs to the field it is completing, so it rests against it rather
		// than against the band the field sits in, with the reserved hint line
		// between them it stood forty-three pixels off and read as a thing that had
		// arrived rather than one the caret had raised.
		const wide = tab.viewportSize();
		if (wide === null) fail("the completion proof needs a measured viewport");
		for (const viewport of [wide, { width: 390, height: 720 }]) {
			await tab.setViewportSize(viewport);
			const bounds = await tab.evaluate(() => {
				const pop = document.getElementById("completePop")?.getBoundingClientRect();
				const field = document.getElementById("composer")?.getBoundingClientRect();
				if (!pop || !field) return null;
				return { gap: Math.round(field.top - pop.bottom), left: pop.left, right: pop.right };
			});
			if (!bounds) fail("the completion list or the field it completes was not there to measure");
			if (bounds.gap < 0 || bounds.gap > 12) {
				fail(`the completion list sits ${bounds.gap}px from the field at ${viewport.width}px`);
			}
			if (bounds.left < 0 || bounds.right > viewport.width) fail("the completion list overflowed the viewport");
		}
		await tab.setViewportSize(wide);

		// Typing / is how a reader finds out what they can do here, so it answers
		// with everything and not with a first handful. Held against the catalog
		// rather than a number written here: what a conversation may run is the
		// room's to decide, and a count in this file would be a second opinion on
		// it that drifts. More than the box holds is the whole point, so the check
		// is that the list is longer than a screenful of it.
		const offered = await tab.evaluate(() => {
			const pop = document.getElementById("completePop");
			const rows = pop?.querySelectorAll("[role=option]").length ?? 0;
			return pop === null ? null : { rows, scrolls: pop.scrollHeight > pop.clientHeight + 1 };
		});
		if (offered === null) fail("the completion list was not there to measure");
		else if (offered.rows < 12) {
			fail(`typing / offered ${offered.rows} commands, which is a handful and not the vocabulary`);
		} else if (!offered.scrolls) {
			fail(`the completion list holds all ${offered.rows} commands without scrolling, so it has grown unbounded`);
		}
		// Leave half the second row visible. Touch scrolling must not pick it,
		// mouse movement can pick it without scrolling, and Up reveals the first.
		const pop = tab.locator("#completePop");
		const held = await pop.evaluate((box) => {
			const row = box.children[1] as HTMLElement;
			box.scrollTop = row.offsetTop + row.offsetHeight / 2;
			row.dispatchEvent(new PointerEvent("pointermove", { bubbles: true, pointerType: "touch" }));
			return box.scrollTop;
		});
		const active = () => tab.getAttribute("#line", "aria-activedescendant");
		if (await active() !== "complete-0") fail("touch scrolling picked a command");
		await pop.evaluate((box) => {
			box.children[1].dispatchEvent(new PointerEvent("pointermove", { bubbles: true, pointerType: "mouse" }));
		});
		await tab.waitForSelector('#line[aria-activedescendant="complete-1"]');
		if (await pop.evaluate((box) => box.scrollTop) !== held) fail("hover scrolled the command list");
		await tab.keyboard.press("ArrowUp");
		if (
			await active() !== "complete-0" ||
			!await pop.evaluate((box) => (box.children[0] as HTMLElement).offsetTop >= box.scrollTop)
		) fail("Up left the selected command above the list");

		const mute = said.filter((row) => row.hint === "");
		if (mute.length > 0) fail(`a command was offered with nothing said about it: ${JSON.stringify(mute)}`);
		const run = said.filter((row) => !row.spoken.includes(", "));
		if (run.length > 0) fail(`a command's name runs into its summary when read out: ${JSON.stringify(run)}`);
		// A granted command is on exactly the lists its capability reached.
		// This tab explicitly claimed the steward in the room's details, so /kick
		// belongs on its list. The second tab holds no steward, and offering /kick
		// there would only teach the refusal.
		await tab.fill("#line", "");
		await tab.type("#line", "/kick");
		await tab.waitForSelector('#completePop [role=option]:has-text("/kick")', { timeout: 10_000 })
			.catch(() => fail("this tab claimed the room's steward, but /kick is not on its list"));
		await second.click("#line");
		await second.fill("#line", "");
		await second.type("#line", "/kick");
		const waiting = await second.evaluate(() =>
			[...document.querySelectorAll("#completePop [role=option]")].map((row) =>
				row.querySelector(".complete-label")?.textContent ?? ""
			)
		);
		if (waiting.includes("/kick")) {
			fail(`/kick was offered to a member the room handed no steward: ${JSON.stringify(waiting)}`);
		}
		await second.fill("#line", "");

		// Possession is more than a slash-command filter. The room's own details
		// present the operation the held capability enables, against the live
		// roster, and ask before acting. Cancel so the rest of this long scene can
		// keep using the second peer.
		await tab.fill("#line", "");
		await tab.click("#roomAbout");
		await tab.click("#convcardModerationTab").catch(() =>
			fail("the held steward did not reveal the Moderation tab")
		);
		const moderate = tab.locator('.entry:has-text("bartholomew-longname") button', {
			hasText: "Ask to leave",
		});
		await moderate.waitFor({ timeout: 10_000 }).catch(() =>
			fail("the held steward did not reveal a room-scoped moderation operation")
		);
		await moderate.click();
		await tab.waitForSelector('[id^="convcardKickConfirm-"]').catch(() =>
			fail("the moderation operation would remove a member without asking first")
		);
		await tab.locator('.confirm button:has-text("Keep here")').click();
		if (await tab.locator('[id^="convcardKickConfirm-"]').count() !== 0) {
			fail("cancelling the moderation operation left its confirmation armed");
		}
		await tab.keyboard.press("Escape");
		await tab.waitForFunction(() => document.getElementById("convcardTitle") === null);

		// Left as the next check found it: a bare slash, mid-typing.
		await tab.type("#line", "/");
		await tab.waitForSelector("#completePop [role=option]", { timeout: 10_000 })
			.catch(() => fail("the command list did not come back"));
	}
	// Typed far enough to name one, the list narrows to it and Enter takes it.
	await tab.type("#line", "me");
	await tab.waitForSelector('#completePop [role=option]:has-text("/me")', { timeout: 10_000 })
		.catch(() => fail("typing /me did not offer the /me command"));
	await tab.press("#line", "Enter");
	if (await tab.inputValue("#line") !== "/me ") fail("accepting /me did not leave an action draft");
	await tab.fill("#line", "/me waves hello");
	await tab.press("#line", "Enter");
	await second.waitForSelector('.sys.action:has-text("✻ web-alice waves hello")', { timeout: 30_000 })
		.catch(() => fail("the second peer did not render /me as an action"));

	// Changing and taking back a line, all the way through: the room hands back a
	// reference to each line it takes, and holding one is the authority. Asked
	// from the other tab as well as this one, because a line changing only for
	// the person who changed it would look identical from here and be useless.
	{
		const said = "frist post";
		await tab.fill("#line", said);
		await tab.press("#line", "Enter");
		await second.waitForSelector(`.bubble:has-text("${said}")`, { timeout: 30_000 })
			.catch(() => fail("the other peer never saw the line that was about to be changed"));

		await tab.fill("#line", "/edit first post");
		await tab.press("#line", "Enter");
		await second.waitForSelector('.bubble:has-text("first post")', { timeout: 30_000 })
			.catch(async () => {
				console.error(
					"EDIT-COMPOSER",
					await tab.evaluate(() => ({
						draft: (document.getElementById("line") as HTMLTextAreaElement | null)?.value,
						completion: document.getElementById("completePop")?.innerText,
						issues: document.getElementById("issues")?.innerText,
					})),
				);
				console.error("EDIT-SOURCE", await tab.locator("body").innerText());
				console.error("EDIT-RECIPIENT", await second.locator("body").innerText());
				fail("an edit never reached the other peer");
			});
		// The old words are gone rather than sitting beside the new ones.
		if (await second.locator(`.bubble:has-text("${said}")`).count() > 0) {
			fail("the line still reads as what it used to say");
		}
		// And it says it moved, so a reader who answered the old words can tell.
		await second.waitForSelector(".edited-said", { timeout: 10_000 })
			.catch(() => fail("a changed line does not say it was changed"));

		await tab.fill("#line", "/delete");
		await tab.press("#line", "Enter");
		await second.waitForSelector(".bubble.withdrawn", { timeout: 30_000 })
			.catch(async () => {
				const there = await second.evaluate(() =>
					[...document.querySelectorAll(".bubble")].map((b) =>
						b.className + ": " + (b.textContent ?? "").slice(0, 30)
					)
				);
				const here = await tab.evaluate(() =>
					[...document.querySelectorAll("#log .sys")].map((s) => (s.textContent ?? "").slice(0, 90))
				);
				const composer = await tab.inputValue("#line");
				fail(
					`the other peer never showed a line as withdrawn; it holds ${
						JSON.stringify(there)
					}, this tab was told ${JSON.stringify(here)}, and its composer holds ${JSON.stringify(composer)}`,
				);
			});
		// It keeps its place and shows none of what it said.
		if (await second.locator('.bubble:has-text("first post")').count() > 0) {
			fail("a withdrawn line still shows what it said");
		}
		await second.waitForSelector('.withdrawn-said:has-text("Message withdrawn")', { timeout: 10_000 })
			.catch(() => fail("a withdrawn line does not say what happened to it"));
	}

	// The pencil changes the line it was pressed on. `/edit` changes the most
	// recent one, so a pencil that only filled the composer with that command
	// would quietly rewrite a different message whenever a reader picked an older
	// one, which is why the composer remembers the line rather than the words.
	{
		for (const said of ["older line", "newer line"]) {
			await tab.fill("#line", said);
			await tab.press("#line", "Enter");
			await second.waitForSelector(`.bubble:has-text("${said}")`, { timeout: 30_000 })
				.catch(async () =>
					fail(`the other peer never saw "${said}": ${await tab.locator(".composer").innerText()}`)
				);
		}
		const older = tab.locator('.bubble:has-text("older line")').last();
		// The controls appear on the message under the pointer, so reach it the way
		// a reader does rather than by making them permanently visible for a test.
		await openLineMenu(older).catch(async () => {
			const state = await tab.evaluate(() => ({
				matches: [...document.querySelectorAll(".bubble")]
					.filter((bubble) => (bubble.textContent ?? "").includes("older line"))
					.map((bubble) => {
						const mark = bubble.querySelector(".line-acts");
						return {
							classes: bubble.className,
							hovered: bubble.matches(":hover"),
							mark: mark == null ? null : getComputedStyle(mark).display,
							box: bubble.getBoundingClientRect().toJSON(),
						};
					}),
				pointer: [...document.querySelectorAll(":hover")].map((node) =>
					`${node.nodeName.toLowerCase()}.${(node as HTMLElement).className ?? ""}`
				),
			}));
			fail(`the older line's menu could not be opened after hover: ${JSON.stringify(state)}`);
		});
		await tab.locator('.line-menu [role=menuitem]:has-text("Edit")').click().catch(async () => {
			const state = await tab.evaluate(() => ({
				matches: [...document.querySelectorAll(".bubble")]
					.filter((bubble) => (bubble.textContent ?? "").includes("older line"))
					.map((bubble) => ({
						classes: bubble.className,
						row: bubble.closest(".row")?.className,
						from: bubble.closest(".row")?.getAttribute("data-from"),
						menuLabel: bubble.querySelector("[aria-haspopup=menu]")?.getAttribute("aria-label"),
						text: bubble.textContent,
					})),
				menu: [...document.querySelectorAll(".line-menu [role=menuitem]")].map((item) => item.textContent),
			}));
			fail(`the older line never gained edit authority: ${JSON.stringify(state)}`);
		});
		if (await tab.inputValue("#line") !== "older line") {
			fail("the pencil did not put that line's words in the composer");
		}
		await tab.waitForSelector("#changing", { timeout: 10_000 })
			.catch(() => fail("the composer does not say it is changing a message rather than writing one"));
		// The words are in the field; so is the caret, at the end of them. Pressed
		// from a menu that closes on the same press, the focus lands on nothing
		// unless it is handed over, and a reader has to click into their own
		// sentence before they can change it.
		const ready = await tab.evaluate(() => {
			const box = document.getElementById("line") as HTMLTextAreaElement | null;
			return {
				focused: document.activeElement === box,
				caret: box?.selectionStart ?? -1,
				end: box?.value.length ?? -1,
				marked: [...document.querySelectorAll(".bubble.changing")].map((b) =>
					(b.textContent ?? "").slice(0, 20)
				),
			};
		});
		if (!ready.focused) fail(`pressing Edit left the caret elsewhere: ${JSON.stringify(ready)}`);
		if (ready.caret !== ready.end) {
			fail(`the caret is not at the end of what is being rewritten: ${JSON.stringify(ready)}`);
		}
		// And the log says which line that is. It matters more than it did when
		// only the newest could be changed: this menu will rewrite any line still
		// held, including one well up the conversation.
		if (ready.marked.length !== 1 || !ready.marked[0].includes("older line")) {
			fail(`the log does not mark the one line being rewritten: ${JSON.stringify(ready.marked)}`);
		}
		await tab.fill("#line", "older line, fixed");
		await tab.press("#line", "Enter");
		await second.waitForSelector('.bubble:has-text("older line, fixed")', { timeout: 30_000 })
			.catch(() => fail("the change made with the pencil never reached the other peer"));
		// The one that says whether the right line moved: the newest line is still
		// the newest and still says what it said.
		const newest = await second.locator(".bubble").last().textContent();
		if (newest === null || !newest.includes("newer line")) {
			fail(`the pencil changed the most recent line instead of the one it was on: ${JSON.stringify(newest)}`);
		}
		// And the composer is a composer again, with nothing held over.
		// The other peer can observe the edit before this caller receives its
		// acknowledgment. Wait for the sender's completion independently.
		await tab.waitForSelector("#changing", { state: "detached", timeout: 10_000 })
			.catch(() => fail("the composer still says it is changing a message after the change was sent"));

		// The note that says it moved comes after the words it qualifies, with a
		// gap: drawn before them it reads as a label on the message rather than a
		// remark at the end of it, and against them it reads as part of what was
		// said.
		await second.waitForSelector(".edited-said", { timeout: 30_000 })
			.catch(() => fail("the other peer's copy of a changed line does not say it changed"));
		const note = await second.evaluate((words) => {
			const said = document.querySelector(".edited-said") as HTMLElement | null;
			const bubble = said?.closest(".bubble") as HTMLElement | null;
			if (said === null || bubble == null) return null;
			// The words are text nodes in the bubble rather than an element of their
			// own, so this asks the bubble's own child order and measures the text
			// with a range over the node that holds it.
			const kids = [...bubble.childNodes];
			const noteAt = kids.indexOf(said);
			let wordsAt = -1;
			let text: DOMRect | null = null;
			for (let at = 0; at < kids.length; at++) {
				const node = kids[at];
				if (node === said || !(node.textContent ?? "").includes(words)) continue;
				wordsAt = at;
				const range = document.createRange();
				range.selectNode(node);
				text = range.getBoundingClientRect();
			}
			const mark = said.getBoundingClientRect();
			return {
				after: wordsAt >= 0 && noteAt > wordsAt,
				gap: text === null ? -1 : Math.round(mark.left - text.right),
				said: said.textContent ?? "",
			};
		}, "older line, fixed");
		if (note === null) fail("a changed line drew no note about it");
		else if (!note.after) fail(`the note that a line changed is drawn before its words: ${JSON.stringify(note)}`);
		else if (note.gap < 3 && note.gap > -1) {
			fail(`the note that a line changed is jammed against the words: ${JSON.stringify(note)}`);
		}

		// And it can be read. Small and quiet is the point of it; unreadable is not,
		// and on this tab's own bubble it sits on the accent fill, where a grey
		// chosen against paper turns to mud. Two measures, because the two bubbles
		// are painted differently, an accent gradient one side and a flat surface
		// the other, and the tool for one cannot answer about the other.
		const overGradient = await bubbleInkContrast(tab, ".row.mine .edited-said");
		if (!("ratio" in overGradient)) {
			fail(`the note on this tab's own changed line could not be measured: ${overGradient.why}`);
		} else if (overGradient.ratio < 4.5) {
			fail(`the note on this tab's own changed line reads at ${overGradient.ratio.toFixed(2)}:1`);
		}
		const overPaper = await inkContrast(second, ".row.them .edited-said");
		if (overPaper === null) fail("the note on the other peer's copy of a changed line could not be measured");
		else if (overPaper.ratio < 4.5) {
			fail(`the note on the other peer's copy reads at ${overPaper.ratio.toFixed(2)}:1 over ${overPaper.saw}`);
		}
	}

	// What the room is about is a capability rather than a rank. The room answers
	// every subscribe with the authority to set it, so this works from a tab that
	// did not open the room, and it reaches everybody including whoever arrives
	// afterwards.
	{
		await tab.fill("#line", "/subject what we are here for");
		await tab.press("#line", "Enter");
		await second.waitForSelector('#subject:has-text("what we are here for")', { timeout: 30_000 })
			.catch(async () => {
				const said = await tab.evaluate(() =>
					[...document.querySelectorAll("#log .sys")].map((s) => (s.textContent ?? "").slice(0, 90)).slice(-3)
				);
				fail(`the subject never reached the other peer; this tab was last told ${JSON.stringify(said)}`);
			});
		// The way to change it is offered because this membership was handed the
		// ability, and pressing it writes the command with what the subject says
		// now, so amending a subject is amending text rather than retyping it.
		await tab.waitForSelector('#subject [aria-label="Change the subject"]', { timeout: 10_000 })
			.catch(() => fail("a member the room handed the subject to was not offered a way to change it"));
		await tab.click('#subject [aria-label="Change the subject"]');
		if (await tab.inputValue("#line") !== "/subject what we are here for") {
			fail(`changing the subject did not write the command: ${JSON.stringify(await tab.inputValue("#line"))}`);
		}
		// A subject can link an object hosted elsewhere. Every reader is offered
		// the link to copy, and amending it writes the link back first.
		const board = "ocapn://board.tcp/s/Ym9hcmQ";
		await tab.fill("#line", `/subject ${board} the board`);
		await tab.press("#line", "Enter");
		await second.waitForSelector(`#subject:has-text("the board") [aria-label="Copy the subject’s link"]`, {
			timeout: 30_000,
		}).catch(() => fail("a linked subject reached the other peer without its link"));
		await tab.click('#subject [aria-label="Change the subject"]');
		if (await tab.inputValue("#line") !== `/subject ${board} the board`) {
			fail(`changing a linked subject lost its link: ${JSON.stringify(await tab.inputValue("#line"))}`);
		}
		// Taking it down is a thing somebody does, so it is an empty
		// subject rather than no subject, and the bar goes rather than sitting
		// there holding a blank. The bar offers it as its own control, which
		// writes the command like the pencil does, so the reader confirms in the
		// composer rather than losing the subject to one slip.
		await tab.click('#subject [aria-label="Take the subject down"]');
		if (await tab.inputValue("#line") !== "/subject -") {
			fail(`the take-down control did not write the command: ${JSON.stringify(await tab.inputValue("#line"))}`);
		}
		await tab.press("#line", "Enter");
		await second.waitForSelector("#subject", { state: "detached", timeout: 30_000 })
			.catch(() => fail("taking the subject down left the bar on screen"));
	}

	// Stepping away is a member's own standing rather than something handed to
	// them, and it is about somebody who is still here: the room says it, and it
	// shows against their name where the question "are they reading this" is
	// actually asked.
	{
		await tab.fill("#line", "/away back in ten");
		await tab.press("#line", "Enter");
		await second.waitForSelector('#members li.away .away-said:has-text("back in ten")', { timeout: 30_000 })
			.catch(async () => {
				const rows = await second.evaluate(() =>
					[...document.querySelectorAll("#members li")].map((li) =>
						li.className + ": " + (li.textContent ?? "").slice(0, 40)
					)
				);
				fail(`the other peer's member list does not show who stepped away: ${JSON.stringify(rows)}`);
			});
		// Bare says you are back, the way it has in every client for thirty years.
		await tab.fill("#line", "/away");
		await tab.press("#line", "Enter");
		await second.waitForSelector("#members li.away", { state: "detached", timeout: 30_000 })
			.catch(() => fail("coming back left the member list saying otherwise"));
	}

	// A notice travels in the line the way an action does, so it needs nothing
	// from the room, and it keeps its author because it is somebody speaking. It
	// names the other member: the point of sending one is to say
	// something without pulling anybody back to their screen.
	{
		await tab.fill("#line", "/notice @bartholomew-longname the build is green again");
		await tab.press("#line", "Enter");
		await second.waitForSelector('.sys.notice:has-text("-web-alice- ")', { timeout: 30_000 })
			.catch(() => fail("a notice did not arrive drawn as one"));
		// Drawing this as a notice rather than an ordinary line says it went quietly.
		if (await second.locator('.bubble:has-text("the build is green again")').count() > 0) {
			fail("a notice was drawn as an ordinary message");
		}
	}

	// Fenced code is posted as ordinary text but rendered as a block. Shortcodes
	// inside it stay source code: rich-text substitution must stop at the fence.
	const fenced = '```ts\nconst launch = ":rocket:";\n```';
	await tab.fill("#line", fenced);
	await tab.press("#line", "Enter");
	await second.waitForFunction(
		() =>
			[...document.querySelectorAll(".code-block code")].some((code) =>
				code.textContent === 'const launch = ":rocket:";'
			),
		undefined,
		{ timeout: 30_000 },
	).catch(() => fail("the second peer did not render the fenced source as an exact code block"));

	// Structured Markdown crosses the real room as authored source. The receiving
	// peer derives the same safe document locally and draws nested GFM structure,
	// rather than trusting HTML supplied by the sender or the room.
	const structured = "## Release\n\n- [x] **core**\n\n| path | state |\n| :--- | ---: |\n| room | ready |";
	await tab.fill("#line", structured);
	await tab.press("#line", "Enter");
	await second.waitForSelector('.bubble .markdown-heading.h2:has-text("Release")', { timeout: 30_000 })
		.catch(() => fail("the second peer did not render the Markdown heading"));
	await second.waitForSelector('.bubble .markdown-task input:checked + p:has-text("core")', { timeout: 30_000 })
		.catch(() => fail("the second peer did not render the read-only task state"));
	await second.waitForSelector('.bubble table th.markdown-align-left:has-text("path")', { timeout: 30_000 })
		.catch(() => fail("the second peer did not render the aligned GFM table"));

	// Admission happens before Send consumes the composer. A file the shared
	// attachment contract refuses leaves both its chip and caption in place so
	// the reader can correct the problem rather than reconstruct the message.
	const invalidName = "x".repeat(300) + ".txt";
	await tab.setInputFiles("#filePick", {
		name: invalidName,
		mimeType: "text/plain",
		buffer: Buffer.from("still here"),
	});
	await tab.fill("#line", "keep this draft");
	await tab.click("#sendBtn");
	if (await tab.inputValue("#line") !== "keep this draft") {
		fail("refusing an invalid attachment consumed its caption");
	}
	await tab.waitForSelector(`.composer-file:has-text("${invalidName}")`, { timeout: 10_000 })
		.catch(() => fail("refusing an invalid attachment removed its composer chip"));
	await tab.click(`.composer-file:has-text("${invalidName}") .composer-file-remove`);
	await tab.fill("#line", "");

	// More files than a message can carry. Keeping every one of them for the
	// reader to correct is the right answer to a file the contract refuses and the
	// wrong one to a folder dropped on the composer: the correction is removing
	// them one press at a time before anything can be sent. What fits is taken and
	// the rest is refused at the gesture, saying so.
	{
		const many = Array.from({ length: 11 }, (_, at) => ({
			name: `spare-${at}.txt`,
			mimeType: "text/plain",
			buffer: Buffer.from(`file ${at}`),
		}));
		await tab.setInputFiles("#filePick", many);
		await tab.waitForFunction(
			() => (document.getElementById("log")?.textContent ?? "").includes("left out"),
			undefined,
			{ timeout: 10_000 },
		).catch(() => fail("dropping more files than a message can carry said nothing about the ones left out"));
		const chips = await tab.locator(".composer-file").count();
		if (chips !== 8) fail(`the composer took ${chips} files onto a message that can carry 8`);
		// And the ones it took are attachable: Send is ready, not refusing.
		if (await tab.isDisabled("#sendBtn")) fail("the files that fit did not make Send ready");
		for (let at = 0; at < chips; at++) await tab.click(".composer-file .composer-file-remove");
		if (await tab.locator(".composer-file").count() !== 0) {
			fail("the composer kept a file after every chip was removed");
		}
	}
	await tab.fill("#line", "");
	await railCompletion.run(tab);
}
