// The rest of a long refusal, on its own card.
//
// The place the error appeared still says that something went wrong, in the
// space it already held. This is the reading surface for the rest of the
// words, selectable, copyable, and not competing with the control they
// answered.
//
// It stands over whatever layer the refusal is in rather than replacing it, so
// closing it puts the reader back exactly where they were, on the control that
// answered.

import { memo, useRef } from "react";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useLast, useModalDialog } from "../behavior/modal.ts";
import { useLayer } from "../behavior/use_layer.ts";
import { ModalHead } from "../controls/ModalHead.tsx";
import { CopyButton } from "../controls/Copy.tsx";
import { copyNamed } from "../../../lib/text/controls.ts";
import { ModalCard } from "../controls/ModalCard.tsx";

export const ErrorDetail = memo(function ErrorDetail() {
	const { layer, open, held, onExited } = useLayer("error");
	const shown = useLast(layer);
	if (!held || shown === null) return null;
	return <ErrorDialog open={open} onExited={onExited} title={shown.title} text={shown.text} />;
});

function ErrorDialog(
	{ open, onExited, title, text }: {
		open: boolean;
		onExited: () => void;
		title: string;
		text: string;
	},
) {
	const browser = useRoomsBrowser();
	const close = useRef<HTMLButtonElement>(null);
	const dialog = useRef<HTMLDialogElement>(null);
	useModalDialog(dialog, () => browser.closeLayer("error"), close, open, onExited);
	return (
		<dialog ref={dialog} className="modal" aria-labelledby="errorTitle">
			<ModalCard>
				<div className="modal-body">
					<ModalHead
						titleId="errorTitle"
						title={title}
						closeId="errorClose"
						closeRef={close}
						actions={<CopyButton text={text} label={copyNamed(title)} size="small" variant="ghost" />}
						onClose={() => browser.closeLayer("error")}
					/>
					<pre id="errorBody" className="error-body">{text}</pre>
				</div>
			</ModalCard>
		</dialog>
	);
}
