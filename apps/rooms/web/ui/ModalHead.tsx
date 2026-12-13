// The first line of every card that opens over the page: what the card is
// about, its name, and the one mark that closes it at the line's end. The name
// is a one-line label: longer than the card is wide, it ends in the ellipsis,
// with its whole text as its title (`Clamp.tsx`). A name cut before it
// reached the card, such as a record titled by the start of a long ask whose
// step the record no longer keeps, says so on a line under it.
//
// Every modal is left the same way, so the dismiss is drawn once here rather
// than by each card. A form's own Cancel beside its submit is an action and
// stays in the form. This is only the way out of the layer. A card with a
// second mark that belongs to the whole card, copying the whole of an error,
// puts it beside the dismiss, in `actions`.

import type { ReactNode, Ref } from "react";
import { ClampLabel, ClampRest } from "./Clamp.tsx";
import { IconButton } from "./IconButton.tsx";
import { modalClose } from "../../lib/text/controls.ts";

export function ModalHead(
	{ titleId, mark, title, rest, closeId, closeRef, actions, onClose }: {
		titleId?: string;
		/** What the card is about, such as a room's hash or lock, drawn before
		 * the name and never held with it. */
		mark?: ReactNode;
		title: ReactNode;
		/** Where the rest of a name cut before it reached the card is, or
		 * null when the name is whole. */
		rest?: ReactNode;
		closeId?: string;
		closeRef?: Ref<HTMLButtonElement>;
		/** Marks that act on the whole card, drawn before the dismiss. */
		actions?: ReactNode;
		onClose?: () => void;
	},
) {
	return (
		<div className="modal-head">
			<h2 id={titleId}>
				{mark != null && <span className="modal-head-mark">{mark}</span>}
				<ClampLabel className="clamp" cut={rest != null}>{title}</ClampLabel>
			</h2>
			{rest != null && <ClampRest>{rest}</ClampRest>}
			{(actions !== undefined || onClose !== undefined) && (
				<span className="modal-head-actions">
					{actions}
					{onClose !== undefined && (
						<IconButton
							id={closeId}
							ref={closeRef}
							className="modal-head-close"
							icon="close"
							label={modalClose}
							title={modalClose}
							size="small"
							variant="ghost"
							onClick={onClose}
						/>
					)}
				</span>
			)}
		</div>
	);
}
