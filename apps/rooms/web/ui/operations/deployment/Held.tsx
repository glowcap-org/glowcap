// Keeps the change steps where their reader has them while the report above
// them leaves and comes back. Saving an edit does both, between one step and
// the next.
import { Component, createRef, type ReactNode, type RefObject } from "react";
import { fillIn, move, pace, still } from "../../behavior/motion.ts";

type Props = {
	/** Whether the report's own sections are drawn above. */
	under: boolean;
	children: (held: RefObject<HTMLElement | null>) => ReactNode;
};

/** Where the steps stood before a change, and whether their reader is there. */
type Stood = { top: number; hold: boolean };

/** The opacity a section's own `data-arrival="fade"` starts from. */
const SECTION_ARRIVAL = .65;

/** How much of `part` shows in `scroll`, in pixels down the page. */
function shown(part: Element, scroll: Element): number {
	const view = scroll.getBoundingClientRect();
	const { top, bottom } = part.getBoundingClientRect();
	return Math.min(bottom, view.bottom) - Math.max(top, view.top);
}

/** Whether the page is scrolled to `section`: half of it shows, or half the
 * view when the section is the taller. A reader working in a terminal has
 * neither pointer nor focus here, so where the page stands is what says they
 * are reading it. */
function reading(section: Element, scroll: Element): boolean {
	const least = Math.min(section.getBoundingClientRect().height, scroll.clientHeight) / 2;
	return scroll.scrollTop > 0 && shown(section, scroll) >= least;
}

/** What the page shows of the steps' reader at one change. */
export interface Seen {
	/** The page is scrolled to the steps. */
	here: boolean;
	/** The page is too short to scroll. */
	fits: boolean;
	/** The command in the steps that has focus. A pressed one keeps it after
	 * its reader scrolls away. */
	focus: object | null;
	/** Any of that command shows. */
	focusShown: boolean;
}

/** Decided as the report leaves. The page it leaves can be too short to
 * scroll, and would then look the same for a reader waiting at its top. Once
 * the page scrolls again, where it stands says where its reader is. */
interface Left {
	/** The reader was at the steps. */
	read: boolean;
	/** The command that had focus out of view. The short page can bring it into
	 * view without its reader going back to it. */
	passed: object | null;
}

export const leaving = (seen: Seen): Left => ({ read: seen.here, passed: seen.focusShown ? null : seen.focus });

/** Whether the steps stay where they are through this change. */
export const holds = (seen: Seen, left: Left): boolean =>
	seen.here || (left.read && seen.fits) || (seen.focusShown && seen.focus !== left.passed);

/** React gives only a class component the moment before it changes the page. */
export class Held extends Component<Props> {
	readonly held = createRef<HTMLElement>();
	private left: Left = { read: false, passed: null };

	override getSnapshotBeforeUpdate(before: Readonly<Props>): Stood | null {
		const section = this.held.current;
		const scroll = section?.closest(".ops-main");
		// Only the report leaving or returning is held. Rows that change in a
		// report that stays are left to the browser.
		if (before.under === this.props.under || section == null || scroll == null) return null;
		const focus = section.contains(document.activeElement) ? document.activeElement : null;
		const seen: Seen = {
			here: reading(section, scroll),
			fits: scroll.scrollHeight <= scroll.clientHeight,
			focus,
			focusShown: focus != null && shown(focus, scroll) > 0,
		};
		if (before.under) this.left = leaving(seen);
		return { top: section.getBoundingClientRect().top, hold: holds(seen, this.left) };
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
