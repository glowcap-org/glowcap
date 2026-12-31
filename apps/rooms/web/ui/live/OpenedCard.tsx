// The opened view's card around whatever it holds: the kind's glyph, the
// title, and the dismiss in its head. It loads with the page, so a reader who
// opens a line before the opened view has loaded sees the card wait in place.
import { type ReactNode, useId, useRef, useState } from "react";
import { liveOpenedFallback } from "../../../lib/text/live.ts";
import { liveRecordUnavailable } from "../../../lib/text/live_opened.ts";
import { liveLoading } from "../../../lib/text/live_parts.ts";
import { Icon } from "../controls/icons.tsx";
import { Submodal } from "../controls/Submodal.tsx";
import { useCardShape } from "./card_shape.ts";
import type { Frame } from "./frame.ts";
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

/** What the opened card's head says for a frame: the object's title, or a
 * held name until it reads, where the rest of a cut title is, and what a
 * reader sets beside the title. */
export function openedHead(frame: Frame): { title: ReactNode; rest: ReactNode; settings: ReactNode } {
	const reading = frame.form === "reading" ? frame.reading : null;
	return {
		title: frame.form === "gone"
			? liveRecordUnavailable
			: reading?.opened.title ?? reading?.title ?? liveOpenedFallback,
		rest: reading?.opened.rest,
		settings: reading?.opened.settings,
	};
}

/** Whether a frame gives the card only words to show. */
export function onlyWords(form: Frame["form"]): boolean {
	return form === "note" || form === "gone";
}

/** The record's place while its first copy is on the way. */
export function OpenedWaiting() {
	return (
		<div className="live-opened-waiting" role="status">
			<span className="live-opened-waiting-said">{liveLoading}</span>
			<span className="ops-loading-line" aria-hidden="true" />
			<span className="ops-loading-line" aria-hidden="true" />
			<span className="ops-loading-line short-line" aria-hidden="true" />
		</div>
	);
}

/** `form` is the frame's the card holds, which sets its shape. */
export function OpenedCard(
	{ kind, title, rest, settings, form, open, onClose, children }: {
		kind: LiveLineKind;
		title: ReactNode;
		/** Where the rest of a title cut before it reached the card is. */
		rest?: ReactNode;
		/** What a reader sets on the object, beside its title. */
		settings?: ReactNode;
		form: Frame["form"];
		open: boolean;
		onClose: () => void;
		children: ReactNode;
	},
) {
	const titleId = useId();
	const card = useRef<HTMLDivElement>(null);
	// The card opens at the size its record takes. One left with only words
	// draws in around them, and stays that size while it asks again.
	const words = onlyWords(form);
	const [compact, setCompact] = useState(words);
	if (form !== "waiting" && compact !== words) setCompact(words);
	useCardShape(card, form, open);
	return (
		<Submodal
			title={title}
			rest={rest}
			titleId={titleId}
			className={openedClass(kind, compact)}
			cardRef={card}
			fixedHeight
			mark={<KindMark kind={kind} />}
			actions={settings}
			open={open}
			onClose={onClose}
		>
			{children}
		</Submodal>
	);
}
