// The Operations links editor never lets a set it could not read, or one that
// moved while the reader was typing, be replaced unseen.
/// <reference lib="dom" />
import "../../support/match_media.ts";
import { assertEquals } from "../../support/assert.ts";
import { holdingsSetChanged, holdingsSetSaved } from "../../../lib/text/operation_answers.ts";
const { capabilitySetReducer, initialCapabilitySetState } = await import(
	"../../../web/ui/settings/CapabilitySetModel.tsx"
);
const { formatOpsBundle, parseOpsBundleDraft } = await import("../../../web/ui/state/operations/bundle.ts");
type State = typeof initialCapabilitySetState;
type Action = Parameters<typeof capabilitySetReducer>[1];
const after = (state: State, ...actions: Action[]): State => actions.reduce(capabilitySetReducer, state);
const set = (name: string) => formatOpsBundle(new Map([["listeners", `ocapn://${name}/s/one`]]));
const first = set("first");
const moved = set("moved");
const loaded = after(initialCapabilitySetState, { kind: "bundle", bundle: first });

Deno.test("a set that could not be read takes no change until a read lands", () => {
	const failed = after(initialCapabilitySetState, { kind: "loadFailed", message: "no answer" });
	assertEquals([failed.loaded, failed.unread, failed.errors], [false, "no answer", []]);
	const read = after(failed, { kind: "bundle", bundle: first });
	assertEquals([read.loaded, read.unread, read.savedBundle], [true, "", first]);
});

Deno.test("a failed reread keeps the last set and the reader's draft", () => {
	const edited = after(loaded, { kind: "draft", draft: parseOpsBundleDraft(moved) });
	const failed = after(edited, { kind: "loadFailed", message: "no answer" });
	assertEquals([failed.loaded, failed.savedBundle, formatOpsBundle(failed.draft)], [true, first, moved]);
});

Deno.test("typed text stands and says the kept set moved under it", () => {
	const typing = after(loaded, { kind: "mode", mode: "text" }, { kind: "text", text: "half a li" });
	const heard = after(typing, { kind: "bundle", bundle: moved });
	assertEquals([heard.text, heard.notice, heard.savedBundle], ["half a li", holdingsSetChanged, moved]);
	const typed = after(heard, { kind: "text", text: "half a link" }, { kind: "error", message: "" });
	assertEquals(typed.notice, holdingsSetChanged, "the next keystroke leaves the warning up");
	const saving = after(typed, { kind: "commitStarted" });
	const refused = after(saving, { kind: "commitFailed", message: "no answer" });
	assertEquals([saving.notice, refused.notice], [holdingsSetChanged, holdingsSetChanged], "a refused save keeps it");
	const wanted = parseOpsBundleDraft(first);
	const saved = after(saving, { kind: "commitSaved", wanted, result: { bundle: first, failures: [] } });
	assertEquals(saved.notice, holdingsSetSaved, "saving over it answers it");
	const same = after(typing, { kind: "bundle", bundle: first });
	assertEquals([same.text, same.notice], ["half a li", ""], "a read of the same set is no news");
});

Deno.test("text nobody has changed follows the kept set", () => {
	const showing = after(loaded, { kind: "mode", mode: "text" });
	const heard = after(showing, { kind: "bundle", bundle: moved });
	assertEquals([heard.text, heard.notice], [moved, ""]);
});
