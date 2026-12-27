// Keeps the change steps where their reader has them while the report above
// them leaves and comes back. Saving an edit does both, between one step and
// the next.
import { Component, createRef, type ReactNode, type RefObject } from "react";
import { move, pace, still } from "../../motion.ts";

type Props = {
	/** Whether the report's own sections are drawn above. */
	under: boolean;
	children: (held: RefObject<HTMLElement | null>) => ReactNode;
};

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
	 * scroll, and would then look the same for a reader waiting at its top. */
	private read = false;

	override getSnapshotBeforeUpdate(before: Readonly<Props>): number | null {
		const section = this.held.current;
		const scroll = section?.closest(".ops-main");
		if (before.under === this.props.under || section == null || scroll == null) return null;
		if (before.under) this.read = reading(section, scroll);
		return this.read || section.contains(document.activeElement) ? section.getBoundingClientRect().top : null;
	}

	override componentDidUpdate(_props: unknown, _state: unknown, stood: number | null): void {
		const section = this.held.current;
		const scroll = section?.closest(".ops-main");
		if (stood == null || section == null || scroll == null) return;
		scroll.scrollTop += section.getBoundingClientRect().top - stood;
		// A page that became too short to hold them lets them travel up. They
		// never travel down, across the sections that just came back.
		const by = stood - section.getBoundingClientRect().top;
		if (by > 0 && !still()) move(section, by, pace(by));
	}

	override render(): ReactNode {
		return this.props.children(this.held);
	}
}
