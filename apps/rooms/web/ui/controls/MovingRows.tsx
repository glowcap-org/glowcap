// A list that moves its own rows.

import { Component, createRef, type HTMLAttributes, type ReactNode } from "react";
import { firstEndingFrom } from "../behavior/end_scroll.ts";
import { fillIn, move, pace, still } from "../behavior/motion.ts";

/** The rows on screen, first to last, and where the top of each stands. */
type Tops = Map<Element, number>;

/** A list before it changed: its rows on screen, all of them, and how tall it
 * was. */
interface Standing {
	tops: Tops;
	rows: ReadonlySet<Element>;
	height: number;
}

/** A list whose rows travel to their new places when others leave or arrive or
 * one opens its question, and whose new rows fade in. What stands under the
 * list travels with its end.
 * React gives only a class component the moment before it changes the page. */
export class MovingRows extends Component<HTMLAttributes<HTMLDivElement>> {
	readonly list = createRef<HTMLDivElement>();

	private rows(): Element[] {
		return [...this.list.current?.querySelectorAll(".entry") ?? []];
	}

	/** The rows are in order down the page, so only the ones on screen are looked
	 * at. */
	private tops(): Tops {
		const tops: Tops = new Map();
		const page = this.list.current?.closest(".ops-main, .modal-body")?.getBoundingClientRect();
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

	override getSnapshotBeforeUpdate(): Standing | null {
		return still() ? null : { tops: this.tops(), rows: new Set(this.rows()), height: this.height() };
	}

	override componentDidUpdate(_props: unknown, _state: unknown, before: Standing | null): void {
		if (before == null) return;
		// The list's own box draws nothing, so its last child holds the room the
		// list had. That can move the page's scroll, so it starts before the rows
		// are read. It also starts before `standing_parts.ts` reads the page, so
		// this margin alone moves what stands under the list.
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
		return <div {...this.props} className="moving-rows" ref={this.list} />;
	}
}
