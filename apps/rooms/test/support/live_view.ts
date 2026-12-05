// What the tests of the live views share: a transcript drawn from a fixed
// frame with no session, the way the page draws it.
/// <reference lib="dom" />
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { TRANSCRIPT_KIND } from "../../lib/application_data.ts";
import type { Transcript, TranscriptEntry } from "../../lib/live/transcript.ts";
import { type Frame, frameOf } from "../../web/ui/live/frame.ts";
import type { LiveCall, LiveKind } from "../../web/ui/live/kind.ts";
import { openedKind } from "../../web/ui/live/opened_kinds.ts";
import { LiveOpenedView } from "../../web/ui/live/LiveOpenedView.tsx";
import type { Followed } from "../../web/ui/session/managed/following.ts";
import { assert } from "../assert.ts";

/** `assert` with the failing condition as its message when the test gave none. */
export function ok(condition: unknown, message = "the expected condition did not hold"): asserts condition {
	assert(condition, message);
}

const registered = openedKind(TRANSCRIPT_KIND);
if (registered == null) throw new Error("the transcript kind is registered");
const kind: LiveKind = registered;

/** A handler that does nothing. */
export const noop = () => {};

const settles: LiveCall = () => Promise.resolve("");

/** The transcript kind's frame for what the store follows. */
export function frame(followed: Followed | null): Frame {
	return frameOf(kind, followed, settles);
}

/** The opened view of what the store follows, as markup. */
export function opened(followed: Followed | null): string {
	return renderToStaticMarkup(createElement(LiveOpenedView, { frame: frame(followed), onRetry: noop }));
}

/** How many times `part` appears in `html`. */
export function count(html: string, part: string): number {
	return html.split(part).length - 1;
}

/** `value` holding `entries` and no others. */
export const withEntries = (value: Transcript, entries: readonly TranscriptEntry[]): Transcript => ({
	...value,
	entries: [...entries],
});
