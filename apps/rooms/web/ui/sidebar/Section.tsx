// One rail section: a label, a "+" with its field, and the rows.
//
// The two sections differ only in what they are called and what they list, so
// this is one component used twice. What it does not own is the field itself:
// that is `NamePanel`, so the panel a section holds and the panel's own rules
// about being open stay two subjects rather than one file.

import { type ReactNode, type RefObject } from "react";
import { AddButton, type AddField, NamePanel } from "./NamePanel.tsx";
import { kept, useArrived } from "../behavior/lazy.ts";

/** How the sidebar's rows make room. The lists work without it, so it comes once
 * they are drawn. */
const loadRowHeights = kept(() => import("./row_heights.ts"));

/** One section of the rail.
 *
 * The field sits *after* the label rather than inside it, which the stylesheet
 * depends on: the label is a flex row, and a field inside it would land beside
 * the "+" instead of below it. */
export function RailSection(
	{ className, title, listId, heading, head, field, children }: {
		className?: string;
		title: string;
		listId: string;
		/** A control can take the place of the plain title. */
		heading?: ReactNode;
		/** The filter panel measures the whole heading row as its anchor. */
		head?: RefObject<HTMLDivElement | null>;
		/** This section's own "+" and the field under it. Where
		 * what is named there lands is stated on the field, so one field answers
		 * for the list however many directories this tab holds. */
		field: AddField;
		children: ReactNode;
	},
) {
	const motion = useArrived(loadRowHeights);
	return (
		<div className={className ? "section " + className : "section"}>
			<div className="section-head overline" ref={head}>
				{heading ?? <span>{title}</span>}
				<AddButton
					id={field.id}
					label={field.label}
					open={field.open}
					canAdd={field.canAdd}
					onOpen={field.onOpen}
				/>
			</div>
			<div className="name-panel-slot">
				<div className="name-panel-content">
					<NamePanel {...field} />
				</div>
			</div>
			<ul id={listId} ref={motion?.animateRowHeights}>{children}</ul>
		</div>
	);
}
