// Keeps the change steps where their reader has them while the report above
// them leaves and comes back. Saving an edit does both, between one step and
// the next.
import { Component, createRef, type ReactNode, type RefObject } from "react";
import { fillIn, move, pace, still } from "../../motion.ts";

type Props = {
	/** Whether the report's own sections are drawn above. */
	under: boolean;
	children: (held: RefObject<HTMLElement | null>) => ReactNode;
};

/** Where the steps stood before a change, and whether their reader is there. */
type Stood = { top: number; hold: boolean };

/** The opacity a section's own `data-arrival="fade"` starts from. */
const SECTION_ARRIVAL = .65;

/** Whether the page is scrolled to `section`: at least half of it shows. A
 * reader working in a terminal has neither pointer nor focus here, so where
 * the page stands is what says they are reading it. */
function reading(section: Element, scroll: Element): boolean {
	const view = scroll.getBoundingClientRect();
	const { top, bottom, height } = section.getBoundingClientRect();
	return scroll.scrollTop > 0 && Math.min(bottom, view.bottom) - Math.max(top, view.top) >= height / 2;
}

/** React gives only a class component the moment before it changes the page. */
export class Held extends Component<Props> {
	readonly held = createRef<HTMLElement>();
	/** Decided as the report leaves. The page it leaves can be too short to
	 * scroll, and would then look the same for a reader waiting at its top.
	 * Once the page scrolls again, where it stands says where its reader is. */
	private read = false;

	override getSnapshotBeforeUpdate(before: Readonly<Props>): Stood | null {
		const section = this.held.current;
		const scroll = section?.closest(".ops-main");
		// Only the report leaving or returning is held. Rows that change in a
		// report that stays are left to the browser.
		if ((before.under && this.props.under) || section == null || scroll == null) return null;
		const here = reading(section, scroll);
		if (before.under) this.read = here;
		return {
			top: section.getBoundingClientRect().top,
			hold: here || (this.read && scroll.scrollHeight <= scroll.clientHeight) ||
				section.contains(document.activeElement),
		};
	}

	override componentDidUpdate(_props: unknown, _state: unknown, stood: Stood | null): void {
		const section = this.held.current;
		const scroll = section?.closest(".ops-main");
		if (stood == null || section == null || scroll == null) return;
		if (stood.hold) scroll.scrollTop += section.getBoundingClientRect().top - stood.top;
		const by = stood.top - section.getBoundingClientRect().top;
		if (Math.abs(by) < 1 || still()) return;
		// A page too short to hold them lets them travel. Up, they go alone. Down,
		// the sections that just came back go with them, so none is crossed, and
		// come out from under the page's head, which stands still.
		if (!stood.hold) fillIn(section, SECTION_ARRIVAL);
		else if (by > 0) move(section, by, pace(by));
		else if (section.parentElement) {
			const body = section.parentElement;
			const timing = pace(by);
			for (const part of body.children) move(part, by, timing);
			const clipPath = "inset(0 -100vmax -100vmax)";
			body.animate([{ clipPath }, { clipPath }], timing);
		}
	}

	override render(): ReactNode {
		return this.props.children(this.held);
	}
}
