// One titled well on an Operations pane.
//
// Every pane is a stack of these, so the shape lives here once: the section,
// the name it is known by, and the well under it.

import { type ReactNode, type Ref, useId } from "react";

/** A section's name over its well, with how many rows are under it. The count
 * is the first thing an operator wants from a page of inventories, and it
 * belongs where the eye already stops.
 *
 * The number of a paged list is the directory's own total, never how many
 * rows this page has read. A count of nothing draws no chip at all: the well under it
 * already says the inventory is empty, and a row of zeros down the page is
 * noise where every one of them is the same word twice. */
export function SectionTitle(
	{ id, count, children }: { id?: string; count?: number; children: ReactNode },
) {
	return (
		<h3 className="well-title overline" id={id} tabIndex={-1}>
			{children}
			{count != null && count > 0 && <span className="ops-section-count">{count}</span>}
		</h3>
	);
}

/** A section a screen reader can find by its title. The title also takes
 * focus when a row that held it leaves (`focus.ts`). */
export function Section({ id, titleId, wellId, title, heading, count, aside, arrives, ref, children }: {
	id?: string;
	titleId?: string;
	wellId?: string;
	ref?: Ref<HTMLElement>;
	title: string;
	/** A control that stands in for the title and says it. */
	heading?: ReactNode;
	count?: number;
	/** A short fact about every row, at the title's end. */
	aside?: string;
	/** Its content comes after the page does, so it fades in. */
	arrives?: boolean;
	children: ReactNode;
}) {
	const own = useId();
	const named = titleId ?? own;
	const name = <SectionTitle id={named} count={count}>{heading || title}</SectionTitle>;
	return (
		<section
			ref={ref}
			className="ops-section"
			id={id}
			aria-label={heading ? title : undefined}
			aria-labelledby={heading ? undefined : named}
			data-arrival={arrives ? "fade" : undefined}
		>
			{aside
				? (
					<div className="ops-section-head">
						{name}
						<span className="entry-meta">{aside}</span>
					</div>
				)
				: name}
			<div className="group well" id={wellId}>{children}</div>
		</section>
	);
}
