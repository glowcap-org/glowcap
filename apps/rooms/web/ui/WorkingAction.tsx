// A commitment that is still happening, and the × that stops it.
//
// The busy button keeps saying what it is doing and is not a second press of
// the same action. That is why it stays unpressable. The × is the same mark
// that stops a file send and takes a chip back: one glyph, a name that says
// the specific wait it ends. It stands on the button's own face, so it takes
// that face's ink: the on-accent tone over amber, the ordinary one elsewhere.

import { Button, type ButtonProps } from "./Button.tsx";
import { IconButton } from "./IconButton.tsx";

export function WorkingAction(
	{ busy, stopLabel, onStop, stopId, children, ...button }: ButtonProps & {
		stopLabel: string;
		/** Absent while there is no way to stop it. */
		onStop: (() => void) | undefined;
		stopId?: string;
	},
) {
	const stoppable = busy === true && onStop != null;
	return (
		<div className="working-action">
			<Button {...button} busy={busy}>
				{children}
			</Button>
			<span
				className="working-stop soft-reveal"
				data-rise
				data-revealed={stoppable || undefined}
				inert={!stoppable}
			>
				<IconButton
					id={stopId}
					disabled={!stoppable}
					icon="close"
					label={stopLabel}
					size="small"
					variant="ghost"
					tone={(button.variant ?? "primary") === "primary" ? "on-accent" : "neutral"}
					onClick={(event) => {
						const stop = event.currentTarget;
						if (document.activeElement === stop) {
							stop.closest(".working-action")?.querySelector<HTMLButtonElement>("button.button")?.focus();
						}
						onStop?.();
					}}
				/>
			</span>
		</div>
	);
}
