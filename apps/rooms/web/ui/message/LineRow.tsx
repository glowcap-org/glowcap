// One speaker's lines as the conversation draws them: a name over their
// bubbles, and the avatar beside them where the place shows one. The log's
// groups and an agent session's turns both draw through it, so a session
// reads as the conversation it came from.
import type { ReactNode } from "react";

export function LineRow(
	{ mine, from, avatar, who, children }: {
		/** Whether the lines are this reader's own, which stand at the far edge. */
		mine: boolean;
		from?: string;
		avatar?: ReactNode;
		/** The name over the lines, or null where none stands. */
		who: ReactNode;
		children: ReactNode;
	},
) {
	return (
		<div className={"row " + (mine ? "mine" : "them")} data-from={from}>
			{avatar}
			<div className="stack">
				{who != null && <div className="who">{who}</div>}
				{children}
			</div>
		</div>
	);
}
