// An arriving line asks whether its change's copy arrived and whether a draft
// holds words put back for it. Each answer comes from the page's own index and
// this tab's copy of the marks, so replaying a long history reads neither the
// shown history nor the browser's storage once per line.
import "../../support/match_media.ts";
import { assertEquals } from "../../assert.ts";
import { PageProjection } from "../../../web/ui/store/projection.ts";
import * as store from "../../../web/ui/store.ts";
import { given, memoryStorage, WORKSPACE } from "../../support/restore_marks.ts";
import { restoredMarksOf, RestoreMarks } from "../../../web/ui/session/managed/restore_marks.ts";
import { MAX_SCROLLBACK } from "../../../web/ui/limits.ts";

const LINES = 2000;

Deno.test("a replayed history asks the page's copy index without reading the shown history", () => {
	const projection = new PageProjection();
	for (let line = 0; line < LINES; line++) store.withCopy(projection, "garden", undefined, `send ${line}`);
	const get = projection.get.bind(projection);
	let reads = 0;
	projection.get = () => {
		reads++;
		return get();
	};
	let held = 0;
	for (let line = 0; line < LINES; line++) if (store.holdsCopy(projection, `send ${line}`)) held++;
	assertEquals([held, store.holdsCopy(projection, "another send"), reads], [LINES, false, 0]);
});

Deno.test("a busy conversation's copies leave a quiet one's late copy found", () => {
	const projection = new PageProjection();
	store.withCopy(projection, "quiet", undefined, "late");
	for (let line = 0; line <= MAX_SCROLLBACK; line++) store.withCopy(projection, "busy", undefined, `send ${line}`);
	assertEquals(
		[
			store.holdsCopy(projection, "late"),
			store.holdsCopy(projection, "send 0"),
			store.holdsCopy(projection, "send 1"),
		],
		[true, false, true],
		"each conversation keeps as many copies as its scrollback",
	);
});

Deno.test("marks of words put back answer from this tab's copy, which another tab's write refreshes", () => {
	const held = new Map<string, string>();
	const { storage, count } = memoryStorage(held);
	let heard: (key: string | null) => void = () => {};
	const marks = new RestoreMarks(WORKSPACE, storage, (listener) => {
		heard = listener;
		return () => {};
	});
	marks.add("dm", given("send 0", "the words"));
	const loaded = count.reads;
	let holding = 0;
	for (let line = 0; line < LINES; line++) {
		if (marks.without("dm", "the words", `send ${line % 2}`) != null) holding++;
	}
	assertEquals([holding, count.reads], [LINES / 2, loaded], "no line reads the browser's storage");
	// Another tab marks a draft, and this tab hears the key it wrote.
	const other = new RestoreMarks(WORKSPACE, storage, () => () => {});
	other.add("room", given("post", "a caption"));
	const before = count.reads;
	heard(`${restoredMarksOf(WORKSPACE)}room`);
	assertEquals([marks.without("room", "a caption", "post"), count.reads - before], ["", 1], "one read, of its key");
	// Another tab clears the browser's storage.
	held.clear();
	heard(null);
	assertEquals([...marks.entries()], []);
	marks.stop();
});
