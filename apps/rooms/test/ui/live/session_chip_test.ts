// A conversation's way into each agent session: one chip for each bot whose
// newest line links a turn, in the field's row beside its send, which
// says how the session stands and opens it. Over each turn in the session's
// view, a mark says where its ask came from, so a reader knows which asks the
// conversation saw. The view's head and plain foot are chrome, its field
// floats over its turns, and a request the reader can answer wears the
// accent.
/// <reference lib="dom" />
import { dirId } from "../../../web/ui/rust/directory_id.ts";
import "../../support/match_media.ts";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { TRANSCRIPT_KIND } from "../../../lib/generated/application_data.ts";
import {
	liveBotStatusWords,
	liveContextShort,
	liveContextUsed,
	liveOpenName,
	liveProgressWords,
	liveRetry,
	liveSessionsMoreName,
	liveSessionTitle,
	liveWaitingOnAskers,
	liveWaitingOnYou,
} from "../../../lib/text/live.ts";
import { liveSessionAnswerName, liveSessionOpenName, liveSessionsMore } from "../../../lib/text/session_chips.ts";
import { liveContextTokens, liveSessionSetup } from "../../../lib/text/live_opened.ts";
import { parseTranscript } from "../../../lib/live/transcript.ts";
import { WHOLE_FULL_SAMPLE } from "../../../lib/generated/transcript_sample.ts";
import type { Conv, Item } from "../../../web/ui/state/chat/conversation.ts";
import { assert, assertEquals } from "../../support/assert.ts";
import { withoutPointerHover } from "../../support/pointer_hover.ts";
import { chipEntrances } from "../../../web/ui/live/chip_entrance.ts";
import type { SessionFollowing, Wanted } from "../../../web/ui/session/following.ts";
import type { RoomsSession } from "../../../web/ui/session/session.ts";
import { fakeHandle } from "../../support/attached_link.ts";
import { registrationId } from "../../support/registration.ts";

const state = await import("../../../web/ui/state/all.ts");
const { FOLLOWED_SESSIONS, followedPosters } = await import("../../../web/ui/live/SessionChips.tsx");
const { LOST, MoreSessions, SessionChipView, sessionRank, SessionRowFace, sessionRowName } = await import(
	"../../../web/ui/live/SessionStanding.tsx"
);
const { namedSession, sessionWanted } = await import("../../../web/ui/live/session_thread.ts");
const { newestTurns } = await import("../../../web/ui/live/SessionRow.tsx");
const { modalCoordinator } = await import("../../../web/ui/behavior/modal.ts");
const { ContinuedDirectResult } = await import("../../../web/ui/live/ContinuedDirectTurn.tsx");
const { keyOf, parentKey } = await import("../../../web/ui/session/following.ts");
const store = new state.RoomsStore();
const noop = () => {};
const context = { used: 61_400, size: 200_000 };

type Standing = Parameters<typeof SessionChipView>[0]["standing"];

function chip(standing: Standing, room: string | null = "#general", mobile = false, brief = false): string {
	return renderToStaticMarkup(
		createElement(SessionChipView, { poster: "editor", room, standing, mobile, brief, onOpen: noop }),
	);
}

Deno.test("DM recovery announces record discovery while individual follows can still load", () => {
	const render = (found: boolean | null) => renderToStaticMarkup(createElement(ContinuedDirectResult, { found }));
	assertEquals(render(null), '<span class="unseen" role="status"></span>');
	assertEquals(render(true), '<span class="unseen" role="status">Found records for pending questions.</span>');
	assertEquals(render(false), '<span class="unseen" role="status">No pending question records found.</span>');
});

Deno.test("a ready session's chip names its bot and how full its context is, and opens the session", () => {
	const html = chip({ progress: null, said: null, asks: false, context });
	const spoken = liveSessionOpenName([liveSessionTitle("editor", "#general"), liveContextUsed(31)]);
	assert(html.includes(`aria-label="${spoken}"`), html);
	assert(html.includes('aria-haspopup="dialog"'), html);
	assert(html.includes('<span class="live-chip-name">editor</span>'), html);
	assert(
		html.includes(
			`title="${liveContextTokens(61_400, 200_000)}" aria-hidden="true">${liveContextShort(31)}</span>`,
		),
		html,
	);
	assert(!html.includes("data-progress") && !html.includes("data-asks"), html);
	const dm = chip({ progress: null, said: null, asks: false, context: null }, null);
	assert(dm.includes(`aria-label="${liveSessionOpenName(["editor"])}"`), "a direct message names the bot alone");
	assert(!dm.includes("live-chip-figure"), "no figure before the agent says how full it is");
});

Deno.test("a dormant direct session names setup on its composer-adjacent chip", () => {
	const html = chip({ progress: null, said: null, asks: false, context: null, setup: true }, null, true);
	assert(html.includes(`aria-label="${liveSessionOpenName(["editor", liveSessionSetup])}"`), html);
	assert(html.includes(`data-setup=""`) && html.includes(`class="live-chip-said">${liveSessionSetup}</span>`), html);
});

Deno.test("a working chip names the step at work, and a waiting one the request, in the accent for one who can answer", () => {
	const working = chip({ progress: "working", said: "cargo test", asks: false, context });
	assert(working.includes('data-progress="working"'), working);
	assert(working.includes('<span class="live-chip-said">cargo test</span>'), working);
	const spoken = liveSessionOpenName([
		liveSessionTitle("editor", "#general"),
		liveProgressWords.working,
		"cargo test",
		liveContextUsed(31),
	]);
	assert(working.includes(`aria-label="${spoken}"`), working);
	const asks = chip({ progress: "waiting", said: "Run git push", asks: true, context });
	assert(asks.includes('data-progress="waiting"') && asks.includes("data-asks"), asks);
	const watches = chip({ progress: "waiting", said: "Run git push", asks: false, context });
	assert(!watches.includes("data-asks"), "a reader who cannot answer sees the wait without the accent");
	const unnamed = chip({ progress: "waiting", said: liveProgressWords.waiting, asks: false, context: null });
	const once = liveSessionOpenName([liveSessionTitle("editor", "#general"), liveProgressWords.waiting]);
	assert(unnamed.includes(`aria-label="${once}"`), "a wait with no named request says so once");
});

Deno.test("a chip whose newest turn's copy stopped where it may be out of date draws its last state dimmed", async () => {
	const { staleStop } = await import("../../../web/ui/live/frame.ts");
	const copy = { revision: "1", state: "{}" };
	assert(staleStop({ phase: "stopped", stopped: "unreachable", copy }), "an unanswered host leaves the copy stale");
	assert(!staleStop({ phase: "stopped", stopped: "closed", copy }), "an ended turn reads as it ended");
	assert(!staleStop({ phase: "following", copy, calls: false }), "a followed copy is current");
	const dim = chip({ progress: "working", stale: true, said: "cargo test", asks: false, context });
	assert(dim.includes('class="live-chip" data-progress="working" data-dim=""'), dim);
	assert(
		!chip({ progress: "working", said: "cargo test", asks: false, context }).includes("data-dim"),
		"a current chip",
	);
});

Deno.test("a chip whose turn waits on the reader says so and opens that turn's record, and others read whom it waits for", () => {
	const mine = chip({ progress: "waiting", said: "Which color?", asks: true, context, waitsOn: liveWaitingOnYou });
	assert(mine.includes(`<span class="live-chip-said">${liveWaitingOnYou}</span>`), mine);
	const answers = liveSessionAnswerName([
		liveSessionTitle("editor", "#general"),
		liveWaitingOnYou,
		"Which color?",
		liveContextUsed(31),
	]);
	assert(mine.includes(`aria-label="${answers}"`), "the press opens the record where the reader answers");
	const theirs = liveWaitingOnAskers(["ann"]);
	const watching = chip({ progress: "waiting", said: "Which color?", asks: false, context, waitsOn: theirs });
	assert(watching.includes(`<span class="live-chip-said">${theirs}</span>`), watching);
	assert(watching.includes('. Opens the session."'), "a reader it does not wait on opens the session");
});

Deno.test("a phone draws the chip's mark and name, and its accessible name keeps the rest", () => {
	const html = chip({ progress: "working", said: "cargo test", asks: false, context }, "#general", true);
	assert(!html.includes("live-chip-said") && !html.includes("live-chip-figure"), html);
	assert(html.includes("cargo test"), "the step is still spoken");
	assert(html.includes(liveContextUsed(31)), "and so is the context use");
	assert(html.includes('<span class="live-chip-name">editor</span>'), "a phone's chip names its bot in words");
	assert(!html.includes("avatar-chip"), "and wears no face in place of the name");
});

Deno.test("a chip among others draws its mark, name, and figure, and its accessible name keeps the step", () => {
	const html = chip(
		{ progress: "working", said: "@devbot7 @devbot8 hang", asks: false, context },
		"#general",
		false,
		true,
	);
	assert(!html.includes("live-chip-said"), "a row of many keeps each chip to its name");
	assert(html.includes("live-chip-figure"), "and still says how full its context is");
	assert(html.includes("@devbot7 @devbot8 hang"), "the step is still spoken");
});

Deno.test("the row leads with a session waiting on the reader, then on anybody, then at work, then ready", () => {
	const order = [
		{ progress: null, asks: false },
		{ progress: "working", asks: false },
		{ progress: "waiting", asks: false },
		{ progress: "waiting", asks: true },
	] as const;
	const ranked = [...order].sort((a, b) => sessionRank(a) - sessionRank(b));
	assertEquals(ranked, [...order].reverse());
});

Deno.test("the page follows a bounded set of sessions, those the reader picked first, then the newest", () => {
	const posters = Array.from({ length: 30 }, (_, at) => `devbot${at + 1}`);
	const followed = followedPosters(posters, []);
	assertEquals(followed, posters.slice(0, FOLLOWED_SESSIONS), "a crowd's newest sessions, up to the bound");
	assert(FOLLOWED_SESSIONS * 4 <= 32, "four follows a session leave half of a session's 64 to the lines and views");
	const picked = followedPosters(posters, ["devbot21", "gone", "devbot2"]);
	assertEquals(picked.slice(0, 2), ["devbot21", "devbot2"], "a session picked from the menu is followed first");
	assertEquals(picked.length, FOLLOWED_SESSIONS, "and the bound holds");
	assert(!picked.includes("gone"), "a bot whose line left the conversation is not followed");
	assertEquals(new Set(picked).size, picked.length, "nor is any twice");
});

Deno.test("the count says more beside chips, and counts every session when it stands alone", () => {
	const count = (among: boolean) =>
		renderToStaticMarkup(
			createElement(MoreSessions, {
				count: 23,
				among,
				asks: false,
				listed: [],
				room: "#general",
				mobile: false,
				onFollow: noop,
			}),
		);
	const beside = count(true);
	assert(beside.includes(`aria-label="${liveSessionsMoreName(23, true)}"`), beside);
	assert(beside.includes(`>${liveSessionsMore(23, true)}</span>`) && !beside.includes("<svg"), beside);
	assert(liveSessionsMoreName(23, true).includes("more"), "a count beside chips adds to them");
	const alone = count(false);
	assert(alone.includes(`aria-label="${liveSessionsMoreName(23, false)}"`), alone);
	assert(!liveSessionsMoreName(23, false).includes("more"), "a count alone is no more than anything");
	assert(
		alone.includes("<svg") && alone.includes(`>${liveSessionsMore(23, false)}</span>`),
		"and wears the session's mark",
	);
	assert(alone.includes('aria-haspopup="menu"') && alone.includes('aria-expanded="false"'), alone);
});

Deno.test("the menu lists a session that lost contact as lost, apart from one the page never followed", () => {
	const row = (standing: Standing | null) =>
		renderToStaticMarkup(createElement(SessionRowFace, { poster: "editor", standing, mobile: false }));
	const lost = row(LOST);
	assert(lost.includes(`<span class="live-chip-said">${liveBotStatusWords.lost}</span>`), lost);
	assert(!lost.includes("data-unknown"), lost);
	assert(sessionRowName("editor", "#general", LOST).includes(liveBotStatusWords.lost), "its name says so too");
	const unknown = row(null);
	assert(unknown.includes("data-unknown") && !unknown.includes(liveBotStatusWords.lost), unknown);
	assert(!sessionRowName("editor", "#general", null).includes(liveBotStatusWords.lost), "a session never followed");
});

Deno.test("a card that leaves while open hands its opener to the card drawn in its place, and only that commit's", async () => {
	const coordinator = modalCoordinator();
	const opener = Object.assign(Object.create(null), { isConnected: true });
	coordinator.handOn(opener);
	assertEquals(coordinator.nextOpener.current, opener, "a lazy card replacing its loading card returns focus there");
	await Promise.resolve();
	assertEquals(coordinator.nextOpener.current, null, "an opener no card took lapses after the commit");
	const asked = Object.assign(Object.create(null), { isConnected: true });
	coordinator.nextOpener.current = asked;
	coordinator.handOn(opener);
	assertEquals(coordinator.nextOpener.current, asked, "an opener already asked for wins");
	coordinator.nextOpener.current = null;
	coordinator.handOn(Object.assign(Object.create(null), { isConnected: false }));
	assertEquals(coordinator.nextOpener.current, null, "a control that left the page is not handed on");
});

Deno.test("a recovered direct turn offers Retry and stays openable after its question is answered", async () => {
	const { ActAvailable } = await import("../../../web/ui/live/act.ts");
	const { ContinuedDirectTurn } = await import("../../../web/ui/live/ContinuedDirectTurn.tsx");
	const { RoomsStoreProvider } = await import("../../../web/ui/state/use_state.ts");
	const { ModalProvider } = await import("../../../web/ui/behavior/modal.ts");
	const { SessionProvider } = await import("../../../web/ui/session/context.tsx");
	const link = "ocapn://scout/recovered-turn";
	const refusal = "The session could not open the record.";
	const dm = new state.RoomsStore();
	dm.set({
		convs: new Map<string, Conv>([["dm", {
			type: "dm",
			id: "scout",
			persistId: "dm-scout",
			key: "dm",
			dir: dirId("127.0.0.1:1"),
			peerRegistrationId: registrationId(7),
			nick: "ada",
			line: { state: "live" },
		}]]),
		access: { status: "active", effective: { permissions: ["interactWorkspace"] } },
	});
	dm.api.getInitialState = dm.api.getState;
	const asked: Wanted[] = [];
	let kept: string | null = null;
	const following = fakeHandle<SessionFollowing>({
		read: (wanted) => {
			asked.push(wanted);
			return kept != null
				? { phase: "following", copy: { revision: "1", state: kept }, calls: false }
				: { phase: "refused", reason: refusal };
		},
	});
	const session = fakeHandle<RoomsSession>({ following });
	const view = (acts = true) =>
		renderToStaticMarkup(
			createElement(
				RoomsStoreProvider,
				{ value: dm },
				createElement(
					SessionProvider,
					{ value: session },
					createElement(
						ModalProvider,
						null,
						createElement(
							ActAvailable.Provider,
							{ value: acts },
							createElement(ContinuedDirectTurn, {
								link,
								poster: "scout",
								conversation: "dm",
								mobile: false,
								open: false,
								onOpen: () => {},
							}),
						),
					),
				),
			),
		);
	const failed = view();
	assert(failed.includes('role="status"') && failed.includes(refusal), failed);
	assert(failed.includes(`>${liveRetry}</`), failed);
	assert(!failed.includes("data-asks"), failed);
	kept = WHOLE_FULL_SAMPLE;
	const recovered = view();
	assert(recovered.includes("data-asks") && recovered.includes(liveWaitingOnYou), recovered);
	assert(!recovered.includes(refusal), recovered);
	assert(!view(false).includes("data-asks"), "a parent gate withholds the Answer shortcut");
	const sample = parseTranscript(WHOLE_FULL_SAMPLE);
	assert(sample != null, "the generated transcript parses");
	const entries = sample.entries.filter((entry) => entry.label !== "question" && entry.ended != null);
	kept = JSON.stringify({ ...sample, head: { ...sample.head, progress: "working" }, entries });
	const working = view();
	assert(working.includes('data-progress="working"') && !working.includes("data-asks"), working);
	assert(working.includes(`aria-label="${liveOpenName(`scout, ${liveProgressWords.working}, run 5`)}"`), working);
	kept = JSON.stringify({ ...sample, head: { ...sample.head, progress: { closed: "done" } }, entries });
	assertEquals(view(), "", "a finished turn no longer occupies the composer row");
	assertEquals(asked, Array.from({ length: 5 }, () => sessionWanted(link, null).turn));
	dm.dispose();
});

/** A line `from` said in the conversation, linking `links`. */
function said(id: number, from: string, links: readonly [string, string][]) {
	return { kind: "chat" as const, id, from, text: "", mine: false, at: id, links };
}

Deno.test("the chip row restores each bot's newest turn from the room or its thread", () => {
	const store = new state.RoomsStore();
	const key = "general";
	const word = "0123456789abcdef0123456789abcdef";
	const history: Item[] = [
		{ ...said(1, "editor", [[TRANSCRIPT_KIND, "ocapn://a/1"]]), place: { kind: "opens", word } },
		said(2, "builder", [[TRANSCRIPT_KIND, "ocapn://b/1"]]),
		{ ...said(3, "Editor", [[TRANSCRIPT_KIND, "ocapn://a/2"]]), place: { kind: "in", word } },
		said(4, "builder", [["terminal", "ocapn://b/t"]]),
		said(5, "ada", []),
	];
	const now = { ...store.get(), histories: new Map([[key, history]]) };
	assertEquals(newestTurns(now, key), "Editor\tocapn://a/2\nbuilder\tocapn://b/1");
	assertEquals(newestTurns(now, "elsewhere"), "", "a conversation with no turn draws no chip");
});

Deno.test("a chip follows its turn as the copy its session is asked through, so the session is reached", () => {
	const { turn, session } = sessionWanted("ocapn://a/2", 9);
	assert(session != null, "a turn that links its session names it");
	assertEquals(parentKey(session), keyOf(turn), "the page asks for a session only through its turn's whole copy");
	assertEquals(sessionWanted("ocapn://a/2", null).session, null, "a turn that links no session names none");
});

Deno.test("withdrawing a turn line falls back to the newest visible turn or removes the chip", () => {
	const key = "general";
	const first = said(1, "builder", [[TRANSCRIPT_KIND, "first-turn"]]);
	const latest = { ...said(2, "Builder", [[TRANSCRIPT_KIND, "second-turn"]]), withdrawn: true };
	const now = store.get();
	assertEquals(newestTurns({ ...now, histories: new Map([[key, [first, latest]]]) }, key), "builder\tfirst-turn");
	assertEquals(
		newestTurns({ ...now, histories: new Map([[key, [{ ...first, withdrawn: true }, latest]]]) }, key),
		"",
	);
});

Deno.test("a chip keeps its session while the newer turn has not named one, so the chip stays put", () => {
	const first = namedSession(null, "previous-turn", { kind: "thread", reference: 9 }, false);
	assertEquals(first, { link: "previous-turn", reference: 9 });
	assertEquals(namedSession(first, "new-turn", null, true), first, "an opening turn keeps the last session");
	assertEquals(namedSession(first, "new-turn", null, false), null, "a finished follow holds no stale session");
	assertEquals(
		namedSession(first, "new-turn", { kind: "thread", reference: 4 }, false),
		{ link: "new-turn", reference: 4 },
		"a turn that names its session moves the chip to it",
	);
});

Deno.test("the session chip reuses only the same turn, thread and display authority", () => {
	const thread = { kind: "thread", reference: 9 };
	const stamp = { generation: 1, token: "first" };
	const first = namedSession(null, "turn", thread, false, stamp);
	assert(first != null, "thread named");
	assert(namedSession(first, "turn", { ...thread }, false, { ...stamp }) === first, "same session");
	assert(namedSession(first, "turn", thread, false, { ...stamp, token: "next" }) !== first, "new token");
	assert(namedSession(first, "turn", thread, false, { ...stamp, generation: 2 }) !== first, "new generation");
	assert(namedSession(first, "next", thread, false, stamp) !== first, "new turn");
	assert(namedSession(first, "turn", { ...thread, reference: 10 }, false, stamp) !== first, "new thread");
});

const source = (path: string) => Deno.readTextFileSync(new URL(`../../../web/ui/${path}`, import.meta.url));

/** The declarations of the one rule whose selector is exactly `selector`. */
function rule(css: string, selector: string): string {
	const at = css.indexOf(`\n${selector} {\n`);
	assert(at >= 0 && css.indexOf(`\n${selector} {\n`, at + 1) < 0, `one rule for ${selector}`);
	return css.slice(at, css.indexOf("\n}", at));
}

Deno.test("a cut always shows: whole text scrolls in its bound with a fading edge", () => {
	const controls = source("styles/clamp.css");
	const whole = rule(controls, ".clamp[data-whole]");
	assert(whole.includes("max-height: calc(10 * 1lh)"), whole);
	assert(whole.includes("overflow-y: auto"), whole);
	// Only text measured as scrolling draws the edge, so text that fits draws none.
	assert(
		rule(controls, ".clamp[data-whole][data-scrolls]").includes("mask-image: var(--clamp-fade)"),
		"step text marked as scrolling draws the fading edge",
	);
	assert(controls.includes("animation-timeline: scroll(self)"), "the fade follows the reader's scroll");
});

Deno.test("a card's row and a chip keep how it stands whole, and the name gives way to it", () => {
	const live = source("styles/live.css");
	// One rule holds both rows: how it stands is whole up to the row's bound,
	// and the name, or a step's label and name, gives way with its ellipsis.
	const name = rule(live, ".live-head > .live-work > :is(.live-title, .live-step),\n.live-chip > .live-chip-name");
	assert(name.includes("flex: 0 1 auto") && name.includes("min-width: 0"), name);
	const said = rule(live, ".live-head > .live-work > .live-meta,\n.live-chip > .live-chip-said");
	assert(said.includes("flex: none") && said.includes("max-width: var(--live-said-most)"), said);
	const head = rule(live, ".live-head");
	assert(head.includes("--live-said-most: calc(100% -") && head.includes("var(--live-name-least)"), head);
	assert(rule(live, ".live-head > .live-work").includes("display: contents"), "the unit lays out on the card's line");
	assert(
		rule(live, ".live-head > .live-work > .live-meta").includes("margin-inline-start: auto"),
		"its words keep the far edge",
	);
	const chip = rule(source("styles/live-thread.css"), ".live-chip");
	assert(chip.includes("display: inline-flex") && chip.includes("--live-said-most:"), chip);
	assert(!/grid-auto-columns|minmax\(0, max-content\)/.test(chip), "a chip shares no width by halves");
	// The card asks for room for a step's label and name beside the longest
	// words of how a turn stands, all of them whole.
	const measure = /--live-measure: (\d+)rem;/.exec(rule(live, ".live-line"));
	assert(measure != null && Number(measure[1]) >= 28, "a card's measure holds a waiting question whole");
	// A phone's card gives up the step's label before the name gives way,
	// and keeps it for a screen reader.
	assert(rule(live, ".live-card").includes("container-type: inline-size"), "the card is the label's container");
	const narrow = live.slice(live.indexOf("@container (width < 20rem) {"));
	assert(narrow.includes(".live-head .live-label {") && narrow.includes("clip-path: inset(50%)"), narrow);
});

Deno.test("the sessions stand in the field's row beside its send, outside its form in React, and not in the header", () => {
	const composer = source("chat/composer/Composer.tsx");
	const form = composer.indexOf("<form");
	const slot = composer.indexOf('<div className="composer-sessions" ref={setSessions} />');
	const send = composer.indexOf('id={id("sendBtn")}');
	const end = composer.indexOf("</form>");
	const beside = composer.indexOf("createPortal(beside, sessions)");
	assert(form < slot && slot < send && send < end, "the slot stands in the form's row, before the send");
	assert(end < beside, "what stands beside the send renders after the form and portals into its row");
	assert(
		source("chat/Conversation.tsx").includes("beside={<ConversationSessions conv={conv} mobile={mobile} />}") &&
			!composer.includes("ConversationSessions"),
		"the main chat stands its chips beside the send, and the composer knows nothing of them",
	);
	assert(
		!composer.includes("live/SessionChips.tsx") &&
			source("live/SessionRow.tsx").includes('import("./SessionChips.tsx")'),
		"a conversation with no bot's turn loads none of the chips' code",
	);
	const row = rule(source("styles/live-thread.css"), ".live-sessions-row");
	assert(
		row.includes("flex-wrap: wrap") && row.includes("overflow: hidden"),
		"chips past one line wrap out of sight",
	);
	assert(!row.includes("overflow-x"), "and the row never scrolls sideways under the reader's thumb");
	assert(
		!source("app/Topbar.tsx").includes("SessionChips"),
		"the header keeps the conversation's title, with no chip in its way",
	);
});

Deno.test("an opened view's head and plain foot are flat chrome, and a session's field ends its turns' region", () => {
	const opened = source("styles/live-opened.css");
	const head = rule(opened, ".live-opened .modal-head,\n.live-detail");
	assert(head.includes("background: var(--opened-chrome)"), head);
	const bar = rule(opened, ".live-status-bar");
	assert(bar.includes("background: var(--opened-chrome)") && bar.includes("border-top: 1px solid var(--rule)"), bar);
	assert(!opened.includes(".live-record::after"), "a plain foot borrows no fade");
	const thread = source("styles/live-thread.css");
	// The session's field is fitted as the conversation's is, by the
	// composer's own clear and fade, so the last line rests as far above it.
	const band = rule(thread, ".live-scroll + .scroll-foot:has(> .live-compose)");
	assert(band.includes("margin-top: calc(-1 * var(--composer-clear))"), "the lines pass behind the field");
	const lines = rule(thread, ".live-scroll:has(+ .scroll-foot > .live-compose) > .record-body");
	assert(lines.includes("padding-bottom: var(--composer-clear)"), "which stands the composer's clear below them");
	assert(!thread.includes("--opened-fade"), "with no fade of the session's own");
	assert(
		rule(source("styles/composer.css"), ".scroll-foot .composer::before").includes("var(--log-fade-h)"),
		"one fade",
	);
	const compose = rule(thread, ".live-compose");
	assert(compose.includes("padding: 0 var(--opened-side)"), "the field spans the card");
	const field = rule(thread, ".live-compose > .composer");
	assert(field.includes("--composer-side: 0"), "the conversation's composer takes the dialog's gutter, not its own");
	const closed = rule(source("styles/composer.css"), ".composer form:not([data-sendable])");
	assert(closed.includes("box-shadow: none"), "a composer nothing can go from keeps the flat well, in either view");
	const request = rule(source("styles/live-forms.css"), ".live-request");
	assert(request.includes("var(--accent)") && request.includes("border-radius: var(--radius-well)"), request);
});

Deno.test("a session's view is the conversation pane in a dialog: its ground, gutter, height, and header", () => {
	const opened = source("styles/live-opened.css");
	const card = rule(opened, ".modal-card.live-opened-conversation");
	assert(card.includes("background: var(--page-bg)"), "the ground the conversation stands on");
	assert(card.includes("--opened-side: var(--log-side)"), "the gutter the conversation's lines and field keep");
	assert(card.includes("width: var(--card-max)"), "the width of the conversation's own column");
	assert(
		rule(opened, ".modal > .modal-card.live-opened-conversation").includes("height: 100%"),
		"as tall as the modal's padding leaves, so its margins match top and bottom",
	);
	const head = rule(opened, ".modal-card.live-opened-conversation .modal-head h2");
	assert(head.includes("font-size: var(--type-title)") && head.includes("font-weight: 800"), "named as the header");
	assert(
		rule(source("styles/workarea.css"), ".row").includes("padding: 2px var(--log-side)"),
		"the log keeps that gutter",
	);
	assert(
		rule(source("styles/composer.css"), ".composer").includes("--composer-side: var(--log-side)"),
		"and its field",
	);
	const thread = source("styles/live-thread.css");
	assert(
		rule(thread, ".thread-log :is(.row, .sys)").includes("padding-inline: 0"),
		"the rows take the dialog's edge",
	);
	assert(
		rule(thread, ".thread-log").includes("margin-top: auto"),
		"a short thread stands at the foot, as the log does",
	);
	assert(!thread.includes(".live-session-ask") && !thread.includes(".live-session-reply"), "no session-only line");
	assert(!thread.includes(".live-compose-well {"), "the field's well is the conversation's, unchanged");
	assert(
		rule(thread, ".live-within").includes("margin-inline-start: var(--gap-tight)"),
		"a turn's session chip keeps a gap from words that run long",
	);
	assert(
		rule(thread, ".live-session-status .live-answer").includes("flex: none"),
		"what opens the waiting turn never gives way to the words beside it",
	);
	const status = rule(thread, ".live-compose .live-session-status");
	assert(status.includes("border: 0") && status.includes("background: none"), "the status is words in the row");
	assert(
		rule(thread, ".live-compose .live-session-status .live-meta").includes("flex-wrap: nowrap"),
		"how the session stands keeps to one line by the send",
	);
	assert(
		/@media \(max-width: 520px\) \{\s*\.live-compose \.live-context-words \{[^}]*clip-path: inset\(50%\)/.test(
			thread,
		),
		"a phone shows the context's figure alone and leaves what it measures to a screen reader",
	);
	const asked = rule(source("styles/live-steps.css"), '.live-entry[data-form="asked"] > .row');
	assert(asked.includes("padding-inline: 0"), "a record's ask takes the record's edge, as a session's does");
});

Deno.test("a group's name, stamps, and avatar land on its bubble's edges, and the sessions by Send keep one gap", () => {
	const work = source("styles/workarea.css");
	assert(rule(work, ".bubble").includes("padding: 7px var(--bubble-pad)"), "the words start past one inset");
	assert(rule(work, ".stack .who").includes("var(--bubble-text)"), "the name stands over the words");
	assert(rule(work, ".time").includes("var(--bubble-text)"), "a stamp under them");
	assert(rule(work, ".row.mine .time").includes("margin: 4px var(--bubble-text) 2px 0"), "and under one's own");
	assert(
		rule(work, ".row:has(> .stack > .who) > .avatar-chip").includes(
			"margin-top: calc(var(--who-line) + var(--gap-line))",
		),
		"the avatar's top is the bubble's, under the name",
	);
	assert(rule(work, ".stack .who").includes("margin: 0 0 var(--gap-line)"), "by the name's own gap");
	assert(
		rule(source("styles/live-thread.css"), ".live-sessions-more").includes(
			"margin-inline-start: calc(var(--gap-tight) - var(--gap-line))",
		),
		"the count past the row's inset keeps the chips' gap",
	);
});

Deno.test("a session's head and an agent's lists hold their shape at a phone's width", () => {
	const thread = source("styles/live-thread.css");
	const opened = source("styles/live-opened.css");
	const phone = opened.slice(
		opened.indexOf("@media (max-width: 820px) {\n\t.modal-card.live-opened .modal-head:has"),
	);
	assert(phone.includes(".modal-card.live-opened .modal-head-actions {\n\t\tdisplay: contents;"), phone);
	assert(
		phone.includes(
			".modal-head-actions > :is(.live-thread-settings, .live-refused, .live-where) {\n\t\torder: 1;\n\t\tflex: 1 0 100%;",
		),
		"a phone's settings, or a turn's producer, take their own line under the name, and the name keeps its width",
	);
	assert(
		rule(opened, ".modal-card.live-opened .modal-head-actions").includes(
			"gap: var(--gap-row)",
		),
		"the settings stand a row's gap from the dismiss",
	);
	assert(rule(thread, ".live-avatar-gap").includes("visibility: hidden"), "an ask's empty avatar column");
	const lists = source("styles/markdown.css");
	assert(
		rule(lists, ":is(.bubble, .live-text) ul").includes("list-style-type: disc"),
		"a message's bullets are full",
	);
	assert(
		rule(lists, ":is(.bubble, .live-text) :is(ul, ol) ul").includes("list-style-type: circle"),
		"and hollow only under another of its own lists, never because a record's steps are a list",
	);
});

Deno.test("a chip the row reaches is filled in, and a bot's first chip while the reader watches arrives", () => {
	const known = new Set(["ada", "bo"]);
	assertEquals(chipEntrances(known, new Set(), ["ada", "bo"]), ["fill", "fill"], "chips reached as the row opens");
	assertEquals(chipEntrances(known, new Set(["ada", "bo"]), ["bo", "ada"]), [null, null], "a chip changing place");
	assertEquals(chipEntrances(known, new Set(["ada"]), ["cy", "ada"]), ["arrive", null], "a bot new to the room");
	assert(!source("styles/live-thread.css").includes("@keyframes"), "no chip rises on every draw");
	assert(source("live/SessionChips.tsx").includes("useChipEntrances(row, conversation, posters, order);"), "used");
});

Deno.test("a chip and a setting wash under a pointer only, and answer a press", () => {
	const thread = source("styles/live-thread.css");
	const touch = withoutPointerHover(thread);
	// A pending setting answers neither the pointer nor a press.
	for (const control of [".live-chip", '.live-setting:not([aria-disabled="true"])']) {
		assert(thread.includes(`${control}:hover {`), `${control} washes under a pointer`);
		assert(!touch.includes(`${control}:hover`), `${control} keeps no wash after a tap`);
		assert(touch.includes(`${control}:active {`), `${control} answers a press`);
	}
	assert(!/\.live-setting:(hover|active)/.test(thread), "a pending setting is not washed");
	assert(!thread.includes(".15s"), "and changes at the page's pace");
});
