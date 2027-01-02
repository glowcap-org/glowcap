// A bot behind its operator link, drawn in its own view: the turns it has
// open, each asked for beneath the bot by its number, or a line saying it has
// none. The bot stands as a fixed frame, so these hold what the view makes of it.
/// <reference lib="dom" />
import "../../../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { BOT_KIND, TRANSCRIPT_KIND } from "../../../../lib/generated/application_data.ts";
import { parseBot } from "../../../../lib/live/bot.ts";
import { BOT_CLOSED, BOT_IDLE, BOT_TWO_TURNS } from "../../../../lib/generated/bot_sample.ts";
import { liveBotStatusWords } from "../../../../lib/text/live.ts";
import { liveLoading } from "../../../../lib/text/live_parts.ts";
import { liveBotIdle, liveBotTurns } from "../../../../lib/text/live_opened.ts";
import { frameOf } from "../../../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind, LiveUnder } from "../../../../web/ui/live/kind.ts";
import { LiveLineView } from "../../../../web/ui/live/LiveLineView.tsx";
import { LiveOpenedView } from "../../../../web/ui/live/LiveOpenedView.tsx";
import { openedKind } from "../../../../web/ui/live/opened_kinds.ts";
import type { Opened } from "../../../../web/ui/session/following.ts";
import { initializeApplication } from "../../../support/application.ts";
import { page } from "../../../support/held_access_page.ts";
import { holdingsBotForget, holdingsBotHidden } from "../../../../lib/text/session_settings.ts";
import { assert, assertEquals } from "../../../support/assert.ts";

await initializeApplication();

function kindOf(word: string): LiveKind {
	const kind = openedKind(word);
	if (kind == null) throw new Error(`the ${word} kind is registered`);
	return kind;
}
const bot = kindOf(BOT_KIND);
const settles: LiveCall = () => Promise.resolve("");

/** A view that has not read any turn yet, and records what it was asked for. */
function reaching(asked: Opened[]): LiveUnder {
	return {
		draws: () => true,
		drawStanding: (opened, draw) => {
			asked.push(opened);
			return draw(null);
		},
		open: () => {},
	};
}

function drawn(state: string, under: LiveUnder): string {
	const frame = frameOf(bot, { phase: "following", copy: { revision: "1", state }, calls: true }, settles, under);
	return renderToStaticMarkup(createElement(LiveOpenedView, { frame, onRetry: () => {} }));
}

Deno.test("every generated bot reads back, and a field the kind does not know is refused", () => {
	for (const state of [BOT_TWO_TURNS, BOT_IDLE, BOT_CLOSED]) assert(parseBot(state) != null, state);
	assertEquals(parseBot(JSON.stringify({ ...JSON.parse(BOT_IDLE), extra: 1 })), null);
	assertEquals(bot.read(BOT_CLOSED, null, null)?.stands, liveBotStatusWords.closed);
	assertEquals(bot.read(BOT_TWO_TURNS, null, null)?.title, "scout");
});

Deno.test("a bot's view asks for each open turn beneath it and lists them", () => {
	const asked: Opened[] = [];
	const html = drawn(BOT_TWO_TURNS, reaching(asked));
	assert(html.includes(liveBotTurns), html);
	assertEquals(
		[...new Set(asked.map((at) => `${at.number} ${at.kind}`))],
		[`1 ${TRANSCRIPT_KIND}`, `2 ${TRANSCRIPT_KIND}`],
	);
	assert(!html.includes(liveBotIdle), "a bot with turns says nothing of having none");
});

Deno.test("a bot with no turn open says so", () => {
	for (const state of [BOT_IDLE, BOT_CLOSED]) {
		const asked: Opened[] = [];
		const html = drawn(state, reaching(asked));
		assert(html.includes(liveBotIdle), html);
		assertEquals(asked, []);
	}
});

Deno.test("a bot's row in Settings names it and says whether it runs, and opens its view", () => {
	for (const [state, status] of [[BOT_TWO_TURNS, "open"], [BOT_CLOSED, "closed"]] as const) {
		const frame = frameOf(bot, { phase: "following", copy: { revision: "1", state }, calls: true }, settles);
		const html = renderToStaticMarkup(
			createElement(LiveLineView, { frame, words: "words", hasText: true, onOpen: () => {}, onRetry: () => {} }),
		);
		assert(html.includes('<strong class="live-title">scout</strong>'), html);
		assert(html.includes(`>${liveBotStatusWords[status]}</span>`), html);
		assert(html.includes('class="live-open"'), html);
	}
});

Deno.test("a bot's view says at its foot whether the bot runs", () => {
	for (const [state, status] of [[BOT_IDLE, "open"], [BOT_CLOSED, "closed"]] as const) {
		const html = drawn(state, reaching([]));
		assert(html.includes('class="live-status-bar"'), html);
		assert(html.includes(`>${liveBotStatusWords[status]}</span>`), html);
	}
});

const { BotOperator, KeptBot } = await import("../../../../web/ui/settings/BotOperator.tsx");
const { CommitmentProvider } = await import("../../../../web/ui/behavior/commitment.tsx");
const { UnsavedForms } = await import("../../../../web/ui/state/view/unsaved_forms.ts");
const { SessionProvider } = await import("../../../../web/ui/session/context.tsx");
const { RoomsStoreProvider } = await import("../../../../web/ui/state/use_state.ts");
const { RoomsTab } = await import("../../../../web/ui/session/tab.ts");

Deno.test("a bot kept in Settings stands on one line with its Forget, as a saved link and its acts do", async () => {
	const f = await page();
	try {
		const html = renderToStaticMarkup(
			createElement(
				RoomsStoreProvider,
				{ value: new RoomsTab().store },
				createElement(
					SessionProvider,
					{ value: f.session },
					createElement(KeptBot, { id: "bot", onForget: () => Promise.resolve() }),
				),
			),
		);
		const line = html.slice(html.indexOf('class="entry-head kept-bot"'));
		assert(line.includes(liveLoading) && line.includes(holdingsBotForget), html);
		// Until the bot is here, its row holds the card a line's object waits
		// in, in the line the bot will stand in, so the bot arriving moves nothing.
		const waiting = renderToStaticMarkup(
			createElement(LiveLineView, {
				frame: { form: "waiting" },
				words: "words",
				hasText: true,
				onOpen: () => {},
				onRetry: () => {},
			}),
		);
		assert(line.includes(`<div class="live-line" tabindex="-1">${waiting}</div>`), html);
	} finally {
		await f.close();
	}
});

Deno.test("Your bots only accepts links on a page that can read and update them", async () => {
	const f = await page();
	try {
		const render = (...keys: string[]) => {
			f.session.permits = (permission) => keys.includes(permission);
			return renderToStaticMarkup(
				createElement(
					CommitmentProvider,
					{ unsavedForms: new UnsavedForms() },
					createElement(
						RoomsStoreProvider,
						{ value: new RoomsTab().store },
						createElement(SessionProvider, { value: f.session }, createElement(BotOperator)),
					),
				),
			);
		};
		const hidden = render("interactWorkspace", "replaceWorkspace");
		assert(hidden.includes(holdingsBotHidden) && !hidden.includes("<form"), hidden);
		const read = render("shareCustody", "manageCustody", "interactWorkspace");
		assert(!read.includes(holdingsBotHidden) && !read.includes("<form"), read);
		const edit = render("shareCustody", "manageCustody", "replaceWorkspace");
		assert(edit.includes("<form"), edit);
	} finally {
		await f.close();
	}
});
