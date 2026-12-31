// Durable work that stopped before it finished, on a card of its own. An
// unknown upstream outcome stays unknown until the original observation
// resumes. The rows load once the card opens (`SessionRecoveryList.tsx`).
import { useProgress } from "../behavior/presentation.ts";
import { Suspense, useEffect, useRef } from "react";
import { Button } from "../controls/Button.tsx";
import { focusUnplaced } from "../behavior/focus.ts";
import { ModalHead } from "../controls/ModalHead.tsx";
import { Refusal } from "../controls/Refusal.tsx";
import { Said } from "../controls/Said.tsx";
import { useHeldModal, useModalDialog } from "../behavior/modal.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import { useOpenChanges } from "../session/managed/changes/open_changes.ts";
import {
	recoveryLead,
	recoveryListAway,
	recoveryListUnread,
	recoveryReading,
	recoveryRetryUpdates,
	recoveryTitle,
	recoveryUpdatesStopped,
} from "../../../lib/text/recovery.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { useRecoveryActs } from "./recovery_acts.ts";
import { ModalCard } from "../controls/ModalCard.tsx";
import { arriving, kept, prefetch } from "../behavior/lazy.ts";
import { ErrorBoundary } from "../controls/ErrorBoundary.tsx";
import { LoadingSurface } from "../controls/Loading.tsx";

/** The rows of the unfinished changes, which load inside their open card. */
const loadRecoveryList = kept(() => import("./SessionRecoveryList.tsx"));

const SessionRecoveryList = arriving(loadRecoveryList, (module) => module.SessionRecoveryList);

export function SessionRecoveryModal(
	{ open, onClose, dismissWhenEmpty = true }: { open: boolean; onClose(): void; dismissWhenEmpty?: boolean },
) {
	const session = useManagedSession();
	const dialog = useRef<HTMLDialogElement>(null);
	const close = useRef<HTMLButtonElement>(null);
	const acts = useRecoveryActs(session, open);
	const { ended } = acts;
	// The rows are drawn once they are read, so their part is fetched beside them.
	useEffect(() => {
		if (open) prefetch(loadRecoveryList);
	}, [open]);
	const { held, onExited } = useHeldModal(open);
	useModalDialog(dialog, onClose, close, open, onExited);
	// The rows, read while the card is open and re-read as the session changes.
	const { rows, changes: items, failure: unread, away } = useOpenChanges(session, open);
	const slow = useProgress(open && rows == null && unread === "");
	// The card closes itself once a read finds nothing open and nothing left
	// to say, not when the notice's count dips: a row being recovered stays
	// open until it lands.
	const empty = rows != null && items.length === 0 && Object.keys(ended).length === 0;
	useEffect(() => {
		if (open && empty && dismissWhenEmpty) onClose();
	}, [open, empty, dismissWhenEmpty, onClose]);
	const leave = () => close.current?.focus({ preventScroll: true });
	// The last row went and what became of it is still said, so the card stays.
	const spent = open && rows != null && items.length === 0;
	useEffect(() => {
		if (spent && focusUnplaced()) leave();
	}, [spent]);
	if (!held) return null;
	return (
		<dialog
			ref={dialog}
			className="modal"
			aria-labelledby="sessionRecoveryTitle"
		>
			<ModalCard className="session-recovery-modal">
				<div className="modal-body">
					<ModalHead
						titleId="sessionRecoveryTitle"
						title={recoveryTitle(items.length)}
						onClose={onClose}
						closeRef={close}
					/>
					{
						/* Held in place until the first read settles, so the count does not
						   change under the reader. A failed read settles it too: the card
						   then says what it could not read, where the count would be. */
					}
					{unread !== ""
						? away
							? <Said kind="warning">{recoveryListAway}</Said>
							: <Said kind="failure">{recoveryListUnread(unread)}</Said>
						: (
							<p className="lead soft-reveal" data-revealed={rows != null || slow || undefined}>
								{slow ? recoveryReading : recoveryLead(items.length)}
							</p>
						)}
					{Object.entries(ended).map(([id, end]) => (
						<Said key={id} kind={end.committed ? "success" : "warning"}>{end.words}</Said>
					))}
					{items.length > 0 && (
						<ErrorBoundary part={recoveryTitle(items.length)}>
							<Suspense
								fallback={<LoadingSurface what={recoveryTitle(items.length)} layout="pane" />}
							>
								<SessionRecoveryList items={items} reading={rows == null} acts={acts} onLeft={leave} />
							</Suspense>
						</ErrorBoundary>
					)}
					{session.updatesFailure != null && (
						<Refusal kind="warning" said={recoveryUpdatesStopped(refusalText(session.updatesFailure))}>
							<Button
								variant="quiet"
								busy={session.updatesRetrying}
								onClick={() =>
									session.retryUpdates()}
							>
								{recoveryRetryUpdates}
							</Button>
						</Refusal>
					)}
				</div>
			</ModalCard>
		</dialog>
	);
}
