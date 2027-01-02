// The log, for a part of a row that changes size after it is drawn. The
// view that scrolls the log, the conversation or an opened session, owns how
// its rows travel. A row that changes where it stands says so here, once
// before the change is drawn and once after it is laid out, and the rows
// around the change travel to their places as they do around a line that
// landed. The log of an opened session reads its lines from the store, so it
// also says here when one lands.
import { Component, type ContextType, createContext, type RefObject, useCallback, useMemo, useRef } from "react";
import type { EndScrollActs } from "../behavior/end_scroll.ts";

/** What the view that scrolls the log does about a change its rows draw. */
interface LogRow {
	/** The change is about to be drawn. */
	changing(): void;
	/** The change is laid out. */
	changed(): void;
	/** A line landed at the log's end, the reader's `own` or somebody else's. */
	landed(own: boolean): void;
}

/** The scrolling view's answers. Outside one there is no log to keep. */
export const LogRowContext = createContext<LogRow>({ changing() {}, changed() {}, landed() {} });

/** Sends a view's rows from where they stood, once, to where a change put them.
 * `stand` reads them before a change, or answers null to leave a change
 * unmoved, and `travel` sends them. Both keep their identity.
 *
 * A row that changes size where it stands draws from its own reading of the
 * store, so the view may not be in its commit. The reading is taken once
 * however many rows change together, and it is answered after the commit: by
 * the view's own effect when that runs, and otherwise before anything is
 * painted. `stood` takes the reading of a change the view itself draws, and
 * `answer` runs once its scroll is set. */
export function useRowTravel<Standing>(
	{ hold, landed }: EndScrollActs,
	stand: () => Standing | null,
	travel: (stood: Standing) => void,
): { stood: RefObject<Standing | null>; answer: () => void; row: LogRow } {
	const stood = useRef<Standing | null>(null);
	const answer = useCallback(() => {
		const was = stood.current;
		stood.current = null;
		if (was == null) return;
		hold();
		travel(was);
	}, [hold, travel]);
	const row = useMemo<LogRow>(() => ({
		changing() {
			if (stood.current == null) stood.current = stand();
		},
		changed: () => queueMicrotask(answer),
		landed,
	}), [answer, stand, landed]);
	return { stood, answer, row };
}

/** Tells the scrolling view that the row it stands in changes size whenever `of`
 * does, and once when the row is first drawn. It draws nothing. */
export class RowChange extends Component<{ of: unknown }> {
	static override contextType = LogRowContext;
	declare context: ContextType<typeof LogRowContext>;
	override componentDidMount(): void {
		this.context.changed();
	}
	override getSnapshotBeforeUpdate(before: Readonly<RowChange["props"]>): null {
		if (before.of !== this.props.of) this.context.changing();
		return null;
	}
	override componentDidUpdate(before: Readonly<RowChange["props"]>): void {
		if (before.of !== this.props.of) this.context.changed();
	}
	override render(): null {
		return null;
	}
}
