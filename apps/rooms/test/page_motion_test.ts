// What a change to the page moves: where each row of a changed log starts
// from, which rows of a roster are arrivals, and how an opened view's record
// takes the same moves.
import { followsLogEnd, NEAR_END, planTravel, readingEnd, type TravelRow } from "../web/ui/panes/log_travel.tsx";
import { arrivals } from "../web/ui/conversation.ts";
import { ARRIVAL, OPEN, pace, TRAVEL } from "../web/ui/motion.ts";
import { recordMoves } from "../web/ui/live/record_travel.ts";
import { assert, assertEquals } from "./assert.ts";

const source = (path: string) => Deno.readTextFileSync(new URL(`../web/ui/${path}`, import.meta.url));

Deno.test("a thread reply cannot take a main-chat reader to the end", () => {
	const latest = { kind: "chat", from: "ann", text: "here", id: 3, at: 0, mine: true } as const;
	assertEquals(followsLogEnd(false, true, latest), true);
	assertEquals(followsLogEnd(false, true, { ...latest, place: { kind: "in", word: "a".repeat(32) } }), false);
	assertEquals(followsLogEnd(false, true, { ...latest, place: { kind: "unreadable" } }), false);
	assertEquals(followsLogEnd(false, true, { ...latest, mine: false }), false);
	assertEquals(followsLogEnd(false, false, latest), false);
	assertEquals(followsLogEnd(true, false, undefined), true);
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
		600,
	);
	assertEquals(starts, [{ by: 40, ...PLACED }, { by: 40, ...PLACED }, { by: 40, ...PLACED }]);
});

Deno.test("a line that lands on rows still moving starts as far off as they are drawn", () => {
	const starts = planTravel([row([400, 440], [360, 400], { underway: 25 }), row(null, [400, 440])], SCREEN, 600);
	assertEquals(starts, [{ by: 40, ...PLACED }, { by: 65, ...PLACED }]);
});

Deno.test("a line taller than the room under the log is covered by the row leaving its place", () => {
	// The row above starts 200 lower, where it stood. The line may start 60
	// lower, so 140 of its top is under that row.
	const starts = planTravel([row([300, 440], [100, 240]), row(null, [240, 440])], SCREEN, 500);
	assertEquals(starts, [{ by: 200, ...PLACED }, { by: 60, covered: 140, until: 1, under: 0 }]);
});

Deno.test("a line with no room under the log is let out where it stands", () => {
	const starts = planTravel([row([400, 440], [360, 400]), row(null, [400, 440])], SCREEN, 440);
	assertEquals(starts[1], { by: 0, covered: 40, until: 1, under: 0 });
});

Deno.test("lines that land together move together, and each is let out as the row above passes it", () => {
	// The card moved up 150 and the lines may start 100 lower, so the card's
	// edge starts 50 into them: over all of the first 36, and 10 of the second.
	const starts = planTravel(
		[
			row([456, 540], [306, 390], { reflows: true }),
			row(null, [394, 430]),
			row(null, [434, 470]),
			row(null, [474, 540]),
		],
		SCREEN,
		640,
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
		600,
	);
	assertEquals(starts, [{ by: 60, ...PLACED }, { by: 0, covered: 60, until: 1, under: 0 }, { by: 0, ...PLACED }]);
});

Deno.test("a row that lands above rows pushed down comes out from under the row before it", () => {
	const starts = planTravel(
		[row([100, 140], [100, 140]), row(null, [144, 200]), row([144, 184], [204, 244])],
		SCREEN,
		600,
	);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: -60, covered: 60, until: 1, under: 0 }, { by: -60, ...PLACED }]);
});

Deno.test("a reader who scrolls toward older lines leaves the end however near it they are", () => {
	assertEquals(readingEnd(20, true), false);
	assertEquals(readingEnd(20, false), true);
	assertEquals(readingEnd(NEAR_END, false), false);
	// At the end, a scroll that moved up came from the log shrinking under it.
	assertEquals(readingEnd(0, true), true);
});

Deno.test("a row that grew at its end starts where it stood", () => {
	const starts = planTravel([row([400, 440], [200, 440])], SCREEN, 500);
	assertEquals(starts, [{ by: 200, ...PLACED }]);
});

Deno.test("what a row gained at its end comes out from under the row after it", () => {
	// A reader at the end: the row's top went up by what it gained, and the
	// row after it stands where it stood.
	const pushedUp = planTravel([row([300, 340], [280, 340]), row([340, 380], [340, 380])], SCREEN, 600);
	assertEquals(pushedUp, [{ by: 20, ...PLACED, under: 20 }, { by: 0, ...PLACED }]);
	// A reader elsewhere: the row stands, and the row after it went down.
	const pushedDown = planTravel([row([300, 340], [300, 360]), row([340, 380], [360, 400])], SCREEN, 600);
	assertEquals(pushedDown, [{ by: 0, ...PLACED, under: 20 }, { by: -20, ...PLACED }]);
	// A row that shrank is drawn whole, and so is one that changes size by its start.
	const shrank = planTravel([row([300, 360], [320, 360]), row([360, 400], [360, 400])], SCREEN, 600);
	assertEquals(shrank, [{ by: -20, ...PLACED }, { by: 0, ...PLACED }]);
	const reflowed = planTravel(
		[row([300, 340], [280, 340], { reflows: true }), row([340, 380], [340, 380])],
		SCREEN,
		600,
	);
	assertEquals(reflowed, [{ by: 0, ...PLACED }, { by: 0, ...PLACED }]);
});

Deno.test("a log that cuts off what passes its end lets a line rise all the way", () => {
	const starts = planTravel([row([300, 440], [100, 240]), row(null, [240, 440])], SCREEN, Infinity);
	assertEquals(starts, [{ by: 200, ...PLACED }, { by: 200, ...PLACED }]);
});

Deno.test("rows close up where one was taken away", () => {
	const starts = planTravel([row([100, 140], [100, 140]), row([184, 224], [144, 184])], SCREEN, 600);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: 40, ...PLACED }]);
});

Deno.test("a row that changes size where it stands travels by its end", () => {
	const starts = planTravel([row([300, 400], [180, 380], { reflows: true })], SCREEN, 600);
	assertEquals(starts, [{ by: 20, ...PLACED }]);
});

Deno.test("a row moved farther than a screen is drawn where it is, and carries nothing", () => {
	const starts = planTravel([row([100, 140], [900, 940]), row(null, [940, 980])], SCREEN, 1200);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: 0, ...PLACED }]);
});

Deno.test("a log that opens with rows nobody saw before leaves them where they are", () => {
	const starts = planTravel([row(null, [100, 140]), row(null, [140, 180])], SCREEN, 600);
	assertEquals(starts, [{ by: 0, ...PLACED }, { by: 0, ...PLACED }]);
});

Deno.test("a roster is filled in once, and after that whoever arrives rises", () => {
	const nobody = { key: "room", names: new Set<string>() };
	const two = { key: "room", names: new Set(["ada", "bo"]) };
	assertEquals(arrivals({ key: "other", names: new Set(["ada"]) }, "room", ["ada", "bo"]), [], "a room just opened");
	assertEquals(arrivals(nobody, "room", []), [], "a room that has not said who is in it");
	assertEquals(arrivals(nobody, "room", ["ada", "bo"]), [], "a room saying who is in it for the first time");
	assertEquals(arrivals(two, "room", ["ada", "bo", "cy"]), [2], "somebody arriving");
	assertEquals(arrivals(two, "room", ["bo"]), [], "somebody leaving");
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

Deno.test("an opened view reads its record before a change and answers it once the scroll is set", () => {
	const view = source("live/LiveOpenedView.tsx");
	assert(view.includes("<RecordStood scroll={ref} drawn={reading} into={stood} />"), "the reading is taken");
	const stick = source("live/stick_to_end.ts");
	const set = stick.indexOf("element.scrollTop = element.scrollHeight;");
	const answered = stick.indexOf("travelRecord(element, was)");
	assert(set >= 0 && answered > set, "and answered after the scroll is set");
	assert(!source("live-steps.css").includes("[data-arrived]"), "a step has no entrance of its own");
	for (const step of ["transcript/Step.tsx", "transcript/Asked.tsx", "transcript/Beneath.tsx"]) {
		assert(!source(`live/${step}`).includes("data-arrived"), step);
	}
});

Deno.test("a far move takes longer than a near one and starts gently, so no frame jumps", () => {
	assertEquals(pace(0).duration, TRAVEL.duration, "a move of nothing keeps the page's travel");
	assert(pace(180).duration > pace(20).duration, "a far move takes longer");
	assert(pace(10_000).duration <= 420, "and never longer than a reader waits");
	assertEquals(pace(-180), pace(180), "up and down are paced alike");
	assert(pace(180).easing.startsWith("cubic-bezier(.3, 0,"), "the easing starts with no jump");
});

Deno.test("a text shown whole draws its fading edge only where it scrolls, and a page under a layer is not scrolled", () => {
	const css = source("clamp.css");
	assert(!css.includes(".clamp[data-whole] {\n\tanimation"), "the edge is not drawn by the whole text alone");
	assert(css.includes(".clamp[data-whole][data-scrolls]"), "it is drawn for text marked as scrolling");
	assert(css.split("data-scrolls").length >= 4, "the mask, the timeline, and reduced motion all wait for the mark");
	assert(
		source("Clamp.tsx").includes(
			'toggleAttribute("data-scrolls", whole && current.scrollHeight > current.clientHeight + 1)',
		),
		"the mark is measured on the element",
	);
	const stream = source("panes/Stream.tsx");
	assert(stream.includes("if (coveredNow.current) return;"), "the page's end is not written under a layer");
	assert(stream.includes("wasCovered.current && !covered"), "and is put back when the layer goes");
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
	assert(!source("live-opened.css").includes("scale(.7)"), "no mark pops in as the view opens");
	assert(!source("live-steps.css").includes("scale(.7)"), "nor does a step's");
	assert(
		source("live-steps.css").includes("grid-template-rows var(--motion-travel) var(--ease-travel),"),
		"a fold opens over a travel",
	);
	const page = source("tokens.css");
	assert(page.includes(`--motion-travel: ${TRAVEL.duration}ms;`), "the page's travel is the script's");
	assert(page.includes(`--ease-travel: ${TRAVEL.easing};`), "and so is its easing");
});

Deno.test("the way back to the newest line comes in the same way in the conversation and an opened view", () => {
	const work = source("workarea.css");
	const show = work.slice(work.indexOf("\n.jump.show {"), work.indexOf("\n}", work.indexOf("\n.jump.show {")));
	assert(show.includes(`animation: jump-in var(--motion-arrive) ${ARRIVAL.easing} backwards`), show);
	assert(source("tokens.css").includes(`--motion-arrive: ${ARRIVAL.duration}ms;`), "an arrival is the script's");
	assert(source("tokens.css").includes(`--motion-open: ${OPEN.duration}ms;`), "an opening uses the shared time");
	assert(!source("live-opened.css").includes(".jump.show"), "with no motion of the view's own");
});
