// Durable work that stopped before it finished, on a card of its own. Each row
// is one retained operation named from its original request, with the one act
// that moves it on. An unknown upstream outcome stays unknown until the
// original observation resumes.
import { useEffect, useRef, useState } from "react";
import { useAsyncAction } from "../async_action.ts";
import { Button } from "../Button.tsx";
import { ModalHead } from "../ModalHead.tsx";
import { Said } from "../Said.tsx";
import { Confirm } from "../Confirm.tsx";
import { useHeldModal, useModalDialog } from "../modal.ts";
import { useManagedSession } from "../session/managed/context.tsx";
import { actVerdicts, type EndedSaid, useOpenChanges } from "../session/managed/open_changes.ts";
import { isRetainedCommandIntent } from "../session/managed/admission.ts";
import { intentKind, letGoReturns } from "../session/managed/sent_words.ts";
import { useRoomsState } from "../hooks.ts";
import {
	recoveryFinish,
	recoveryKeep,
	recoveryLead,
	recoveryLetGo,
	recoveryLetGoAsk,
	recoveryLetGoLabel,
	recoveryLetGoSay,
	recoveryListAway,
	recoveryListUnread,
	recoveryOperationDetails,
	recoveryPickUp,
	recoveryRetryUpdates,
	recoveryRowHint,
	recoveryStatus,
	recoverySubject,
	recoveryUpdatesStopped,
} from "../../../lib/text/recovery.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { recoveryTitle } from "../../../lib/text/page.ts";
import { ModalCard } from "../ModalCard.tsx";

export function SessionRecoveryModal(
	{ open, onClose, dismissWhenEmpty = true }: { open: boolean; onClose(): void; dismissWhenEmpty?: boolean },
) {
	const session = useManagedSession();
	const dialog = useRef<HTMLDialogElement>(null);
	const close = useRef<HTMLButtonElement>(null);
	const [said, setSaid] = useState<Readonly<Record<string, string>>>({});
	// What became of each change an act here ended, by its id. Its row is gone,
	// so the words name the change.
	const [ended, setEnded] = useState<Readonly<Record<string, EndedSaid>>>({});
	const verdicts = useRef<ReturnType<typeof actVerdicts> | null>(null);
	useEffect(() => {
		if (!open) {
			setSaid({});
			setEnded({});
			return;
		}
		const heard = actVerdicts(session.effects, (id, words) => setEnded((prior) => ({ ...prior, [id]: words })));
		verdicts.current = heard;
		return () => {
			heard.stop();
			verdicts.current = null;
		};
	}, [open, session]);
	const [acting, setActing] = useState<string | null>(null);
	// The open question stays while its row does, so a background retry that
	// briefly changes the row cannot take it away. What it says follows the
	// row, so letting go ends the change the way the question last said.
	const [asking, setAsking] = useState<string | null>(null);
	// One act at a time: each changes the same session's receipts, and two at
	// once would race for them. Letting go removes the receipt for good.
	const recovery = useAsyncAction(
		async (_signal, id: string, act: "complete" | "acquire" | "release", label: string) => {
			setActing(id);
			setSaid((prior) => ({ ...prior, [id]: "" }));
			const run = async () => {
				if (act === "acquire") await session.actions.recoverAcquisition(id);
				else if (act === "complete") await session.completeOperation(id);
				// Letting go ends the change on every line that shows it.
				else await session.releaseOperation(id);
				if (act === "release") setAsking((open) => open === id ? null : open);
			};
			try {
				const heard = verdicts.current;
				await (heard == null ? run() : heard.run(id, label, run));
			} catch (error) {
				setSaid((prior) => ({ ...prior, [id]: refusalText(error) }));
			}
		},
	);
	const convs = useRoomsState((state) => state.convs);
	const { held, onExited } = useHeldModal(open);
	useModalDialog(dialog, onClose, close, open, onExited);
	// The rows, read while the card is open and re-read as the session changes.
	const { rows, changes: items, failure: unread, away } = useOpenChanges(session, open);
	const busy = recovery.busy ? acting : null;
	const act = (id: string, kind: "complete" | "acquire" | "release", label: string) =>
		void recovery.run(id, kind, label);
	// The card closes itself once a read finds nothing open and nothing left
	// to say, not when the notice's count dips: a row being recovered stays
	// open until it lands.
	const empty = rows != null && items.length === 0 && Object.keys(ended).length === 0;
	useEffect(() => {
		if (open && empty && dismissWhenEmpty) onClose();
	}, [open, empty, dismissWhenEmpty, onClose]);
	const conversation = (id: string) => {
		for (const row of convs.values()) if (row.type !== "directory" && row.persistId === id) return row.id;
		return null;
	};
	const diagnostics = new Map(
		[...session.effects.diagnostics, ...session.actions.diagnostics].map((row) => [row.operation, row]),
	);
	const intents = new Map<string, readonly unknown[] | Record<string, unknown>>();
	for (const operation of session.pendingOperations) intents.set(operation.id, operation.request.originalIntent());
	// A change the session never sent is named by what it asked, though the
	// page holds no request for it, as after a reload.
	for (const [id, intent] of session.effects.unsent.entries()) {
		if (!intents.has(id)) intents.set(id, intent);
	}
	const subject = (id: string) => {
		const original = intents.get(id);
		if (
			isRetainedCommandIntent(original) &&
			original[3].every((arg): arg is string => typeof arg === "string")
		) {
			return recoverySubject(original[2], original[3], conversation);
		}
		if (original != null && !Array.isArray(original) && "upload" in original) {
			return recoverySubject("upload", [String(original.conversation)], conversation);
		}
		return recoverySubject("", [], conversation);
	};
	// Each row the card shows, by name, so one that ends while the card is open
	// leaves its words when its row is gone.
	useEffect(() => {
		verdicts.current?.show(
			items.map((item) => [item.id, subject(item.id)]),
			(words) => recoverySubject("say", [words.conversation, words.text], conversation),
		);
	});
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
							<p className="lead soft-reveal" data-revealed={rows != null || undefined}>
								{recoveryLead(items.length)}
							</p>
						)}
					{Object.entries(ended).map(([id, end]) => (
						<Said key={id} kind={end.committed ? "success" : "warning"}>{end.words}</Said>
					))}
					<div className={items.length === 0 ? undefined : "group well"}>
						<ul className="entries" id="sessionRecoveryList" aria-busy={rows == null}>
							{items.map((item) => {
								const move = item.act;
								return (
									<li
										className="entry"
										key={item.id}
										data-operation={item.id}
										data-status={item.status}
										data-resumable={item.resumable === true}
									>
										<div className="entry-head" data-one-line>
											<span className="entry-name">{subject(item.id)}</span>
											<span
												className="tag"
												data-tone={item.state === "unknown"
													? "warn"
													: item.state === "committed" || item.state === "saving"
													? undefined
													: "quiet"}
											>
												{recoveryStatus[item.state]}
											</span>
											{(move != null || item.letGo) && asking !== item.id && (
												<div className="actions">
													{item.letGo && (
														<Button
															variant="quiet"
															disabled={busy != null}
															onClick={() => setAsking(item.id)}
														>
															{recoveryLetGoAsk}
														</Button>
													)}
													{move != null && (
														<Button
															variant="quiet"
															busy={busy === item.id}
															disabled={busy != null}
															onClick={() => act(item.id, move, subject(item.id))}
														>
															{item.state === "committed" || item.state === "saving"
																? recoveryFinish
																: recoveryPickUp}
														</Button>
													)}
												</div>
											)}
										</div>
										<p className="hint guidance">{recoveryRowHint[item.state]}</p>
										{asking === item.id && (
											<Confirm
												label={recoveryLetGoLabel}
												say={recoveryLetGoSay(
													item.ending,
													item.state === "saving",
													letGoReturns(item.ending, intents.get(item.id)),
													intentKind(intents.get(item.id)),
												)}
												keep={recoveryKeep}
												commit={recoveryLetGo}
												busy={busy === item.id}
												onKeep={() => setAsking(null)}
												onCommit={() => act(item.id, "release", subject(item.id))}
											/>
										)}
										{said[item.id] && <Said kind="failure">{said[item.id]}</Said>}
										{
											/* What the session recorded about this operation, for whoever has
										   to diagnose it: after everything the reader decides from, and
										   folded, because few readers need it. */
										}
										{diagnostics.has(item.id) && (
											<details className="disclosure">
												<summary>{recoveryOperationDetails}</summary>
												<pre className="error-body">{JSON.stringify(diagnostics.get(item.id), null, 2)}</pre>
											</details>
										)}
									</li>
								);
							})}
						</ul>
					</div>
					{session.updatesFailure != null && (
						<>
							<Said kind="warning">{recoveryUpdatesStopped(refusalText(session.updatesFailure))}</Said>
							<div className="actions">
								<Button
									variant="quiet"
									busy={session.updatesRetrying}
									onClick={() => session.retryUpdates()}
								>
									{recoveryRetryUpdates}
								</Button>
							</div>
						</>
					)}
				</div>
			</ModalCard>
		</dialog>
	);
}
