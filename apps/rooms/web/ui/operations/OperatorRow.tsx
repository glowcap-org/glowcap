// The head of one row an operator can act on.

import type { ReactNode } from "react";
import { TickName } from "../controls/TickBar.tsx";

/** What a row is called, the short facts about it, and the act on it. The facts
 * follow the name on a wide page. On a phone they stand under it, and the act
 * stands beside both. */
export function OperatorRowHead({ tick, name, act, children }: {
	/** The box that ticks the row. Its name ticks it too. */
	tick?: ReactNode;
	name: string;
	act?: ReactNode;
	children?: ReactNode;
}) {
	return (
		<div className="entry-head ops-row-head">
			<div className="ops-row-said">
				<TickName tick={tick}>{name}</TickName>
				{children && <span className="ops-row-facts">{children}</span>}
			</div>
			{act && <div className="actions">{act}</div>}
		</div>
	);
}
