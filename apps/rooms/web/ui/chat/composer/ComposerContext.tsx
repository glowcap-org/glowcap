import type { ReactNode } from "react";
import {
	composerEditingFiles,
	composerEditingMessage,
	composerEmptiesLine,
	composerReturnsDraft,
	composerReturnToDraft,
	composerStopEditing,
} from "../../../../lib/text/controls.ts";
import { IconButton } from "../../controls/IconButton.tsx";
import { useTextArrival } from "../../behavior/text_arrival.ts";

/** A condition that changes what Send will do, with its way back to ordinary writing. */
export function ComposerContext({ id, children, dismissLabel, dismiss, busy }: {
	id: string;
	children: ReactNode;
	dismissLabel: string;
	dismiss: () => void;
	busy?: boolean;
}) {
	const copy = useTextArrival<HTMLSpanElement>(children);
	return (
		<div id={id} className="composer-context" data-arrival="rise">
			<span ref={copy} className="composer-context-said">{children}</span>
			<IconButton icon="close" size="small" variant="ghost" label={dismissLabel} busy={busy} onClick={dismiss} />
		</div>
	);
}

/** Say what the composer holds in place of the reader's own next line, and how
 * to return to that. */
export function ComposerEditContext({ id, empty, files, changes, dismiss }: {
	id: string;
	empty: boolean;
	files: boolean;
	/** Whether it changes a line already posted. */
	changes: boolean;
	dismiss: () => void;
}) {
	if (!changes) {
		return (
			<ComposerContext id={id} dismissLabel={composerReturnToDraft} dismiss={dismiss}>
				{composerReturnsDraft}
			</ComposerContext>
		);
	}
	return (
		<ComposerContext id={id} dismissLabel={composerStopEditing} dismiss={dismiss}>
			{empty ? composerEmptiesLine : files ? composerEditingFiles : composerEditingMessage}
		</ComposerContext>
	);
}
