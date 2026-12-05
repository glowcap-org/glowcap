// How full an agent's context is, as the chip and the session's foot say it.
import type { ThreadContext } from "../../../../lib/live/thread.ts";
import { liveContextShort } from "../../../../lib/text/live.ts";
import { liveContextTokens } from "../../../../lib/text/live_opened.ts";

/** The share of the context in use, in whole percent, or null for a context
 * of no size. It reads 100 only once the context is full, and at least 1 once
 * any of it is used. */
export function contextPercent(context: ThreadContext): number | null {
	const { used, size } = context;
	if (size === 0) return null;
	if (used >= size) return 100;
	return Math.min(99, Math.max(used > 0 ? 1 : 0, Math.round((used / size) * 100)));
}

/** How full the context is as a chip's figure: the short percentage, and the
 * token counts a pointer over it shows. Null before the agent says, or for a
 * context of no size. */
export function contextFigure(context: ThreadContext | null): { figure: string; title: string } | null {
	const percent = context == null ? null : contextPercent(context);
	if (context == null || percent == null) return null;
	return { figure: liveContextShort(percent), title: liveContextTokens(context.used, context.size) };
}
