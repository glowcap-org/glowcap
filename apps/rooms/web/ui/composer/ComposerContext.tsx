import type { ReactNode } from "react";
import {
	composerEditingFiles,
	composerEditingMessage,
	composerEmptiesLine,
	composerStopEditing,
} from "../../../lib/text/controls.ts";
import { IconButton } from "../IconButton.tsx";

/** A condition that changes what Send will do, with its way back to ordinary writing. */
export function ComposerContext({ id, children, dismissLabel, dismiss, busy }: {
	id: string;
	children: ReactNode;
	dismissLabel: string;
	dismiss: () => void;
	busy?: boolean;
}) {
	return (
		<div id={id} className="composer-context">
			<span className="composer-context-said">{children}</span>
			<IconButton icon="close" size="small" variant="ghost" label={dismissLabel} busy={busy} onClick={dismiss} />
		</div>
	);
}

/** Say what sending an edit will do and how to return to writing a new line. */
export function ComposerEditContext({ id, empty, files, dismiss }: {
	id: string;
	empty: boolean;
	files: boolean;
	dismiss: () => void;
}) {
	return (
		<ComposerContext id={id} dismissLabel={composerStopEditing} dismiss={dismiss}>
			{empty ? composerEmptiesLine : files ? composerEditingFiles : composerEditingMessage}
		</ComposerContext>
	);
}
