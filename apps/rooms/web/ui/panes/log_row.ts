// The log, for a part of a row that changes size after it is drawn. The
// stream owns where the log is scrolled and how its rows travel, and does
// both when a line lands. A row that changes where it stands lands nothing,
// so it says so here, once before the change is drawn and once after it is
// laid out. A reader who was at the end stays there, and the rows around the
// change travel to their places as they do around a line that landed.
import { Component, type ContextType, createContext } from "react";

/** What the stream does about a row that changes size where it stands. */
export interface LogRow {
	/** The change is about to be drawn. */
	changing(): void;
	/** The change is laid out. */
	changed(): void;
}

/** The stream's answers. Outside a stream there is no log to keep. */
export const LogRowContext = createContext<LogRow>({ changing() {}, changed() {} });

/** Tells the stream that the row it stands in changes size whenever `of`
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
