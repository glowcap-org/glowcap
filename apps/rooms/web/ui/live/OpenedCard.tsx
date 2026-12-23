// The opened view's card around whatever it holds: the kind's glyph, the
// title, and the dismiss in its head. It loads with the page, so a reader who
// opens a line before the opened view has loaded sees the card wait in place.
import { type ReactNode, useId } from "react";
import { Icon } from "../icons.tsx";
import { Submodal } from "../Submodal.tsx";
import type { LiveLineKind } from "./kind.ts";

/** The opened card's class, which sets its shape before any copy arrives. A
 * card with only words to show is compact, whatever its kind. */
export function openedClass(kind: LiveLineKind, compact = false): string {
	if (compact) return "live-opened live-opened-compact";
	return kind.shape === "read" ? "live-opened" : `live-opened live-opened-${kind.shape}`;
}

/** The kind's glyph, which the title stands beside. The title names the
 * object, so the glyph is not read aloud. */
export function KindMark({ kind }: { kind: LiveLineKind }) {
	return (
		<span className="live-kind" aria-hidden="true">
			<Icon name={kind.icon} size={16} />
		</span>
	);
}

export function OpenedCard(
	{ kind, title, rest, settings, open, onClose, compact = false, children }: {
		kind: LiveLineKind;
		title: ReactNode;
		/** Where the rest of a title cut before it reached the card is. */
		rest?: ReactNode;
		/** What a reader sets on the object, beside its title. */
		settings?: ReactNode;
		open: boolean;
		compact?: boolean;
		onClose: () => void;
		children: ReactNode;
	},
) {
	const titleId = useId();
	return (
		<Submodal
			title={title}
			rest={rest}
			titleId={titleId}
			className={openedClass(kind, compact)}
			fixedHeight={!compact}
			mark={<KindMark kind={kind} />}
			actions={settings}
			open={open}
			onClose={onClose}
		>
			{children}
		</Submodal>
	);
}
