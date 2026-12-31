import { type MouseEventHandler, type ReactNode, useContext } from "react";
import { composerAttach, composerEmoji } from "../../../lib/text/controls.ts";
import { composerHintFormatting } from "../../../lib/text/writing.ts";
import { IconButton } from "../controls/IconButton.tsx";
import { ComposerScope } from "./pops.tsx";

/** The compose controls beside the send action. The conversation says which
 * tools are available, and this row presents them as they take their place.
 * A field that takes no words has no use for them, so the row says why it is
 * closed instead (`panes/Composer.tsx`). `children` stay either way. */
export function ComposerTools({ enabled, mobile, emojiOpen, onAttach, onToggleEmoji, onFormatting, children }: {
	enabled: boolean;
	mobile: boolean;
	emojiOpen: boolean;
	onAttach: (() => void) | undefined;
	onToggleEmoji: () => void;
	onFormatting: MouseEventHandler<HTMLButtonElement> | undefined;
	children?: ReactNode;
}) {
	const scope = useContext(ComposerScope);
	const id = (name: string) => name + scope;
	return (
		<div className="composer-actions-left">
			{
				/* Drawn only where a file can go: a direct line, or a room whose
		    membership holds the files facet. A control that can never work
		    is not disabled but absent, the way the subject control is absent
		    without the subject facet. A file that arrives anyway, by paste
		    or drop, is told why in the log by the one admission all three
		    ways share. */
			}
			{enabled && onAttach !== undefined && (
				<IconButton
					id={id("attachBtn")}
					data-arrival="rise"
					icon="clip"
					label={composerAttach}
					size={mobile ? "large" : "normal"}
					variant="ghost"
					onMouseDown={(e) => e.preventDefault()}
					onClick={onAttach}
				/>
			)}
			{enabled && (
				<IconButton
					id={id("emojiBtn")}
					icon="smile"
					label={composerEmoji}
					size={mobile ? "large" : "normal"}
					variant="ghost"
					aria-controls={id("emojiPop")}
					aria-expanded={emojiOpen}
					onMouseDown={(e) => e.preventDefault()}
					onClick={onToggleEmoji}
				/>
			)}
			{
				/* The way to the writing help. On a wide screen it is a link in
		    the hint under an empty field. A phone draws no hint, so the
		    same way stands here among the tools instead. */
			}
			{enabled && mobile && (
				<IconButton
					id={id("composerFormatting")}
					data-arrival="rise"
					icon="help"
					label={composerHintFormatting}
					size="large"
					variant="ghost"
					disabled={onFormatting === undefined}
					onClick={onFormatting}
				/>
			)}
			{children}
		</div>
	);
}
