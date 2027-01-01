// What a change to the page moves: where each row of a changed log starts
// from, which rows of a roster are arrivals, and how an opened view's record
// takes the same moves.
import { ownPost, planTravel, type TravelRow } from "../../../web/ui/message/log_travel.tsx";
import type { RoomMemberState } from "../../../lib/room/presence.ts";
import { arrivals } from "../../../web/ui/state/chat/conversation.ts";
import { ARRIVAL, NEAR_MOVE, OPEN, pace, TRAVEL } from "../../../web/ui/behavior/motion.ts";
import { PRESENTATION } from "../../../web/ui/behavior/presentation.ts";
import { recordMoves } from "../../../web/ui/live/record_travel.ts";
import { assert, assertEquals } from "../../support/assert.ts";

const source = (path: string) => Deno.readTextFileSync(new URL(`../../../web/ui/${path}`, import.meta.url));

Deno.test("a barred control dims when a busy mark would come", () => {
	assertEquals(source("styles/page.css").match(/--wait-shown: (.+)s;/)?.[1], `${PRESENTATION.busy / 1000}`.slice(1));
});

Deno.test("a thread reply cannot take a main-chat reader to the end", () => {
	const latest = { kind: "chat", from: "ann", text: "here", id: 3, at: 0, mine: true } as const;
	assertEquals(ownPost(latest), true);
	assertEquals(ownPost({ ...latest, place: { kind: "in", word: "a".repeat(32) } }), false);
	assertEquals(ownPost({ ...latest, place: { kind: "unreadable" } }), false);
	assertEquals(ownPost({ ...latest, mine: false }), false);
	assertEquals(ownPost(undefined), false);
});

const SCREEN = 600;
const PLACED = { covered: 0, until: 1, under: 0 };

function row(was: [number, number] | null, now: [number, number], more: Partial<TravelRow> = {}): TravelRow {
	return {
		was: was == null ? null : { top: was[0], bottom: was[1] },
		now: { top: now[0], bottom: now[1] },
		reflows: false,
		underway: 0,
		...more,
	};
}

Deno.test("a line that lands rises with the rows it pushed up", () => {
	const starts = planTravel(
		[row([400, 440], [360, 400]), row([440, 480], [400, 440]), row(null, [440, 480])],
		SCREEN,
	);
	assertEquals(starts, [{ by: 40, ...PLACED }, { by: 40, ...PLACED }, { by: 40, ...PLACED }]);
});

Deno.test("a line that lands on rows still moving starts as far off as they are drawn", () => {
	const starts = planTravel([row([400, 440], [360, 400], { underway: 25 }), row(null, [400, 440])], SCREEN);
	assertEquals(starts, [{ by: 40, ...PLACED }, { by: 65, ...PLACED }]);
});

Deno.test("a line taller than the room under the log rises all the way with the rows before it", () => {
	const starts = planTravel([row([300, 440], [100, 240]), row(null, [240, 440])], SCREEN);
	assertEquals(starts, [{ by: 200, ...PLACED }, { by: 200, ...PLACED }]);
});

Deno.test("lines that land together above a row are each let out as the row before them passes", () => {
	// The card moved up 150 and the row after the lines moved up 100, so the
	// card's edge starts 50 into them: over all of the first 36, and 10 of
	// the second.
	const starts = planTravel(
		[
			row([456, 540], [306, 390], { reflows: true }),
			row(null, [394, 430]),
			row(null, [434, 470]),
			row([574, 610], [474, 510]),
		],
		SCREEN,
	);
	assertEquals(starts, [
		{ by: 150, ...PLACED },
		{ by: 100, covered: 50, until: 1, under: 0 },
		{ by: 100, covered: 10, until: 0.2, under: 0 },
		{ by: 100, ...PLACED },
	]);
});

Deno.test("a row that lands between two that stood moves as the one after it", () => {
	// The card above moved up to make room and the line below did not move, so
	// the new row stands still and the card uncovers it.
	const starts = planTravel(
		[row([300, 400], [240, 340], { reflows: true }), row(null, [344, 400]), row([404, 440], [404, 440])],
		SCREEN,
	);
	assertEquals(starts, [{ by: 60, ...PLACED }, { by: 0, covered: 60, until: 1, under: 0 }, { by: 0, ...PLACED }]);
});

Deno.test("a row that lands above rows pushed down comes out from under the row before it", () => {
	const starts = planTravel(
		[row([100, 140], [100, 140]), row(null, [144, 200]), row([144, 184], [204, 244])],
		SCREEN,
	);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: -60, covered: 60, until: 1, under: 0 }, { by: -60, ...PLACED }]);
});

Deno.test("a row that grew at its end starts where it stood", () => {
	const starts = planTravel([row([400, 440], [200, 440])], SCREEN);
	assertEquals(starts, [{ by: 200, ...PLACED }]);
});

Deno.test("what a row gained at its end comes out from under the row after it", () => {
	// A reader at the end: the row's top went up by what it gained, and the
	// row after it stands where it stood.
	const pushedUp = planTravel([row([300, 340], [280, 340]), row([340, 380], [340, 380])], SCREEN);
	assertEquals(pushedUp, [{ by: 20, ...PLACED, under: 20 }, { by: 0, ...PLACED }]);
	// A reader elsewhere: the row stands, and the row after it went down.
	const pushedDown = planTravel([row([300, 340], [300, 360]), row([340, 380], [360, 400])], SCREEN);
	assertEquals(pushedDown, [{ by: 0, ...PLACED, under: 20 }, { by: -20, ...PLACED }]);
	// A row that shrank is drawn whole, and so is one that changes size by its start.
	const shrank = planTravel([row([300, 360], [320, 360]), row([360, 400], [360, 400])], SCREEN);
	assertEquals(shrank, [{ by: -20, ...PLACED }, { by: 0, ...PLACED }]);
	const reflowed = planTravel(
		[row([300, 340], [280, 340], { reflows: true }), row([340, 380], [340, 380])],
		SCREEN,
	);
	assertEquals(reflowed, [{ by: 0, ...PLACED }, { by: 0, ...PLACED }]);
});

Deno.test("rows close up where one was taken away", () => {
	const starts = planTravel([row([100, 140], [100, 140]), row([184, 224], [144, 184])], SCREEN);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: 40, ...PLACED }]);
});

Deno.test("a row that changes size where it stands travels by its end", () => {
	const starts = planTravel([row([300, 400], [180, 380], { reflows: true })], SCREEN);
	assertEquals(starts, [{ by: 20, ...PLACED }]);
});

Deno.test("a row moved farther than a screen is drawn where it is, and carries nothing", () => {
	const starts = planTravel([row([100, 140], [900, 940]), row(null, [940, 980])], SCREEN);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: 0, ...PLACED }]);
});

Deno.test("a log that opens with rows nobody saw before leaves them where they are", () => {
	const starts = planTravel([row(null, [100, 140]), row(null, [140, 180])], SCREEN);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: 0, ...PLACED }]);
});

Deno.test("a roster is filled in once, and after that whoever arrives rises", () => {
	const rows = (...names: string[]) =>
		names.map((name): [string, RoomMemberState] => [
			name,
			{ online: true, away: "" },
		]);
	const nobody = { key: "room", members: new Map(rows()) };
	const two = { key: "room", members: new Map(rows("ada", "bo")) };
	assertEquals(arrivals(null, "room", rows("ada")), [], "first render");
	assertEquals(arrivals(two, "other", rows("cy")), [], "switching rooms");
	assertEquals(arrivals(nobody, "room", []), []);
	assertEquals(arrivals(nobody, "room", rows("ada", "bo")), "fill");
	assertEquals(arrivals(two, "room", rows("cy", "bo", "dee", "ada")), [0, 2]);
	assertEquals(arrivals(two, "room", rows("bo")), [], "somebody leaving");
	assertEquals(arrivals(two, null, []), [], "no room");
});

Deno.test("an opened record moves as the log does: its rows within it, and a card that grew lets its edge down", () => {
	assertEquals(recordMoves({ record: 100, card: 400 }, { record: 100, card: 426 }), {
		parts: true,
		rows: true,
		edge: 26,
	}, "a step that grows the card");
	assertEquals(recordMoves({ record: 100, card: 700 }, { record: 100, card: 700 }), {
		parts: true,
		rows: true,
		edge: 0,
	}, "a step in a full card");
	assertEquals(
		recordMoves({ record: 100, card: 400 }, { record: 130, card: 430 }).rows,
		false,
		"a record the card moved carries its rows",
	);
	assertEquals(recordMoves({ record: 100, card: 426 }, { record: 100, card: 400 }), {
		parts: false,
		rows: true,
		edge: 0,
	}, "a card that shrank draws its foot where it stands");
});

Deno.test("an opened view reads its record before a change", () => {
	const view = source("live/LiveOpenedView.tsx");
	assert(view.includes("<RecordStood scroll={ref} drawn={reading} into={stood} />"), "the reading is taken");
	assert(!source("styles/live-steps.css").includes("[data-arrived]"), "a step has no entrance of its own");
	for (const step of ["transcript/Step.tsx", "transcript/Asked.tsx", "transcript/Beneath.tsx"]) {
		assert(!source(`live/${step}`).includes("data-arrived"), step);
	}
});

Deno.test("a near move keeps the page's travel, and a far one lengthens from it and starts gently", () => {
	assertEquals(pace(0), TRAVEL, "a move of nothing keeps the page's travel");
	assertEquals(pace(NEAR_MOVE), TRAVEL, "a move of two lines keeps the page's travel");
	assertEquals(pace(-NEAR_MOVE), TRAVEL, "up as down");
	assert(
		Math.abs(pace(NEAR_MOVE + 1e-9).duration - TRAVEL.duration) < 1e-6,
		"the duration is continuous at the threshold",
	);
	assertEquals(
		pace(NEAR_MOVE + 100).duration,
		TRAVEL.duration + 120,
		"a far move adds its distance past the threshold",
	);
	assert(pace(NEAR_MOVE + 100).duration > pace(NEAR_MOVE + 10).duration, "a farther move takes longer");
	assertEquals(pace(10_000).duration, 420, "and never longer than a reader waits");
	assertEquals(pace(-180), pace(180), "up and down are paced alike");
	assert(/^cubic-bezier\([^,]+, 0,/.test(pace(180).easing), "a far move starts with no jump");
});

Deno.test("a status that changes is filled in where it stands, and a step folds at the log's pace", () => {
	const marks = source("live/Marks.tsx");
	assert(
		marks.includes("useFilledIn<HTMLButtonElement & HTMLSpanElement>(word)"),
		"the mark, and the mark that stops",
	);
	assert(marks.split("ref={drawn}").length === 3, "each form of the mark is filled in");
	assert(source("live/LiveWork.tsx").includes("useFilledIn<HTMLSpanElement>(said)"), "and the words");
	assert(source("live/transcript/TranscriptLine.tsx").includes("useFilledIn<"), "as the line's step is");
	assert(!source("styles/live-opened.css").includes("scale(.7)"), "no mark pops in as the view opens");
	assert(!source("styles/live-steps.css").includes("scale(.7)"), "nor does a step's");
	assert(
		source("styles/live-steps.css").includes("grid-template-rows var(--motion-travel) var(--ease-travel),"),
		"a fold opens over a travel",
	);
	const page = source("styles/tokens.css");
	assert(page.includes(`--motion-travel: ${TRAVEL.duration}ms;`), "the page's travel is the script's");
	assert(page.includes(`--ease-travel: ${TRAVEL.easing};`), "and so is its easing");
});

Deno.test("the way back to the newest line comes in the same way in the conversation and an opened view", () => {
	const work = source("styles/workarea.css");
	const show = work.slice(work.indexOf("\n.jump.show {"), work.indexOf("\n}", work.indexOf("\n.jump.show {")));
	assert(show.includes(`animation: jump-in var(--motion-arrive) ${ARRIVAL.easing} backwards`), show);
	assert(
		source("styles/tokens.css").includes(`--motion-arrive: ${ARRIVAL.duration}ms;`),
		"an arrival is the script's",
	);
	assert(
		source("styles/tokens.css").includes(`--motion-open: ${OPEN.duration}ms;`),
		"an opening uses the shared time",
	);
	assert(!source("styles/live-opened.css").includes(".jump.show"), "with no motion of the view's own");
});
