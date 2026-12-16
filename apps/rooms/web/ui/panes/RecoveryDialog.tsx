// The unfinished-changes card's own dialog: its surface, its title, and the
// mark that closes it. What it holds arrives later, in its own chunk, so the
// dialog opens once and keeps its focus while the list replaces the loading
// sheen. Its title counts the changes its opener knows of.
import { type ReactNode, useRef } from "react";
import { useHeldModal, useModalDialog } from "../modal.ts";
import { ModalCard } from "../ModalCard.tsx";
import { ModalHead } from "../ModalHead.tsx";
import { recoveryTitle } from "../../../lib/text/page.ts";

/** The dialog, titled for `count` changes. */
export function RecoveryDialog({ open, onClose, count, children }: {
	open: boolean;
	onClose: () => void;
	count: number;
	children: ReactNode;
}) {
	const dialog = useRef<HTMLDialogElement>(null);
	const close = useRef<HTMLButtonElement>(null);
	const { held, onExited } = useHeldModal(open);
	useModalDialog(dialog, onClose, close, open, onExited);
	if (!held) return null;
	return (
		<dialog
			ref={dialog}
			className="modal"
			aria-labelledby="sessionRecoveryTitle"
			onCancel={(event) => {
				event.preventDefault();
				onClose();
			}}
		>
			<ModalCard className="session-recovery-modal">
				<div className="modal-body">
					<ModalHead
						titleId="sessionRecoveryTitle"
						title={recoveryTitle(count)}
						onClose={onClose}
						closeRef={close}
					/>
					{children}
				</div>
			</ModalCard>
		</dialog>
	);
}
