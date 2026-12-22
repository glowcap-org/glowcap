// A card that opens over another card, for a subject that is a form or a
// row's own set of acts rather than one question: the session data and
// access editors over Settings, handing an archive account over a
// conversation card, a room's links over the operator page. It is the
// ordinary modal card with the ordinary head, and what differs between them
// is only the width each asks for.
//
// It is drawn at the end of the document wherever it is written, so it looks
// the same over every host. Left where a line writes it, it would sit inside
// that line's bubble, whose rules for the line's own text would set its
// lists, links, and paragraphs. A render with no document, as a test draws
// markup, leaves it in place.
//
// A form earns one. A question does not. A question belongs to the row that
// raised it and stays inline there, which is `Confirm` and its own reasons.

import { type ReactNode, useRef } from "react";
import { createPortal } from "react-dom";
import { ModalCard } from "./ModalCard.tsx";
import { ModalHead } from "./ModalHead.tsx";
import { SurfaceShown } from "./async_action.ts";
import { useHeldModal, useModalDialog, usePageEnd } from "./modal.ts";

export function Submodal(
	{ title, titleId, rest, mark, actions, className = "", fixedHeight, open, onClose, onExited, children }: {
		title: ReactNode;
		/** Where the rest of a title cut before it reached the card is, as `ModalHead` takes it. */
		rest?: ReactNode;
		titleId: string;
		/** What the card is about, drawn before its name, as `ModalHead` takes it. */
		mark?: ReactNode;
		/** Marks that act on the whole card, before the dismiss, as `ModalHead` takes them. */
		actions?: ReactNode;
		className?: string;
		fixedHeight?: boolean;
		open: boolean;
		onClose(): void;
		/** Release the form and its draft after the last visible frame. */
		onExited?(): void;
		children: ReactNode;
	},
) {
	const dialog = useRef<HTMLDialogElement>(null);
	const close = useRef<HTMLButtonElement>(null);
	const { held, onExited: release } = useHeldModal(open);
	useModalDialog(dialog, onClose, close, open, () => {
		release();
		onExited?.();
	});
	const end = usePageEnd();
	if (!held) return null;
	const card = (
		<dialog ref={dialog} className="modal" aria-labelledby={titleId}>
			<ModalCard className={className} fixedHeight={fixedHeight}>
				<div className="modal-body">
					<ModalHead
						titleId={titleId}
						mark={mark}
						title={title}
						rest={rest}
						actions={actions}
						closeRef={close}
						onClose={onClose}
					/>
					<SurfaceShown.Provider value={open}>{children}</SurfaceShown.Provider>
				</div>
			</ModalCard>
		</dialog>
	);
	return end == null ? card : createPortal(card, end);
}
