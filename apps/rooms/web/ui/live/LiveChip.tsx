// A live object as one chip that opens its own view: a mark, the object's
// name, how it stands, and a figure at its end. Beside the conversation's send
// stands one for each agent session there (`SessionChips.tsx`), and a turn's
// record holds one for the session it ran in by its status
// (`transcript/Within.tsx`), so the two views point at each other with one
// component, from the same corner.
import type { ReactNode } from "react";
import { ClampLabel } from "../controls/Clamp.tsx";
import type { ProgressWord } from "./Marks.tsx";

/** What a chip shows, which a kind may draw as its line. */
export function LiveChipFace(
	{ mark, name, unseen = null, said = null, figure, figureTitle }: {
		mark: ReactNode;
		name: string;
		/** Words said with the name that the chip does not show. */
		unseen?: string | null;
		/** How the object stands, when that is worth the room. */
		said?: string | null;
		/** A short figure at the chip's end, such as how full a context is. */
		figure: string | null;
		/** The figure in full, which a pointer over it shows. The short figure
		 * is not read aloud, so a chip named by its words says it in full. */
		figureTitle?: string;
	},
) {
	return (
		<>
			<span className="live-chip-mark" aria-hidden="true">{mark}</span>
			<ClampLabel className="live-chip-name">
				{name}
				{unseen != null && <span className="unseen">{unseen}</span>}
			</ClampLabel>
			{said != null && said !== "" && <ClampLabel className="live-chip-said">{said}</ClampLabel>}
			{figure != null && (
				<span className="live-chip-figure" title={figureTitle} aria-hidden="true">
					{figure}
				</span>
			)}
		</>
	);
}

/** The chip as a control. `asks` marks work that waits on this reader, in
 * the accent, and `dim` the last state known of work whose copy stopped.
 * `label` is the chip's accessible name, or its words when left out, which
 * then hold every word it shows. */
export function LiveChip(
	{ children, progress = null, asks = false, dim = false, setup = false, label, onOpen }: {
		children: ReactNode;
		progress?: ProgressWord | null;
		asks?: boolean;
		dim?: boolean;
		setup?: boolean;
		label?: string;
		onOpen: (opener: HTMLElement) => void;
	},
) {
	return (
		<button
			type="button"
			className="live-chip"
			data-progress={progress ?? undefined}
			data-asks={asks ? "" : undefined}
			data-dim={dim ? "" : undefined}
			data-setup={setup ? "" : undefined}
			aria-haspopup="dialog"
			aria-label={label}
			onClick={(event) => onOpen(event.currentTarget)}
		>
			{children}
			<span className="clamp-chevron" aria-hidden="true" />
		</button>
	);
}
