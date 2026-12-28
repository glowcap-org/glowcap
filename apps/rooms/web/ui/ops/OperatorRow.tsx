// The head of one row an operator can act on, and the list that moves its rows.

import { Component, createRef, type HTMLAttributes, type ReactNode } from "react";
import { firstEndingFrom } from "../end_scroll.ts";
import { fillIn, move, pace, still } from "../motion.ts";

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
				{tick ? <label className="entry-name">{tick}{name}</label> : <span className="entry-name">{name}</span>}
				{children && <span className="ops-row-facts">{children}</span>}
			</div>
			{act && <div className="actions">{act}</div>}
		</div>
	);
}

/** The rows on screen, first to last, and where the top of each stands. */
type Tops = Map<Element, number>;

/** A list before its rows changed: the ones on screen, all of them, and how
 * tall it was. */
interface Standing {
	tops: Tops;
	rows: ReadonlySet<Element>;
	height: number;
}

interface Props extends HTMLAttributes<HTMLDivElement> {
	/** The rows drawn. The list moves when these change. */
	rows: readonly unknown[];
}

/** A list whose rows travel to their new places when others leave or arrive,
 * and whose new rows fade in. What stands under the list travels with its end.
 * React gives only a class component the moment before it changes the page. */
export class OperatorRows extends Component<Props> {
	readonly list = createRef<HTMLDivElement>();

	private rows(): Element[] {
		return [...this.list.current?.querySelectorAll(".entry") ?? []];
	}

	/** The rows are in order down the page, so only the ones on screen are looked
	 * at. */
	private tops(): Tops {
		const tops: Tops = new Map();
		const page = this.list.current?.closest(".ops-main")?.getBoundingClientRect();
		if (page == null) return tops;
		const rows = this.rows();
		for (let at = firstEndingFrom(rows, page.top); at < rows.length; at++) {
			const { top } = rows[at].getBoundingClientRect();
			if (top > page.bottom) break;
			tops.set(rows[at], top);
		}
		return tops;
	}

	private height(): number {
		const list = this.list.current;
		const first = list?.firstElementChild, last = list?.lastElementChild;
		return first == null || last == null
			? 0
			: last.getBoundingClientRect().bottom - first.getBoundingClientRect().top;
	}

	override getSnapshotBeforeUpdate(before: Readonly<Props>): Standing | null {
		return before.rows === this.props.rows || still()
			? null
			: { tops: this.tops(), rows: new Set(this.rows()), height: this.height() };
	}

	override componentDidUpdate(_props: unknown, _state: unknown, before: Standing | null): void {
		if (before == null) return;
		// The list's own box draws nothing, so its last child holds the room the
		// list had. That can move the page's scroll, so it starts before the rows
		// are read.
		const grew = this.height() - before.height;
		if (Math.abs(grew) >= 1) {
			this.list.current?.lastElementChild?.animate(
				[{ marginBottom: `${-grew}px` }, { marginBottom: "0px" }],
				{ ...pace(grew), composite: "add" },
			);
		}
		const now = [...this.tops()];
		const moved = now.map(([row, top]) => {
			const was = before.tops.get(row);
			return was == null ? null : was - top;
		});
		// Rows that move together keep one pace, or one would run over another.
		// A row that comes on screen travels with the one before it.
		const timing = pace(Math.max(0, ...moved.map((by) => Math.abs(by ?? 0))));
		let by = moved.find((by) => by != null);
		now.forEach(([row], at) => {
			by = moved[at] ?? by;
			if (by != null && before.rows.has(row)) move(row, by, timing);
			else fillIn(row);
		});
	}

	override render(): ReactNode {
		const { rows: _, ...list } = this.props;
		return <div {...list} className="ops-rows" ref={this.list} />;
	}
}
