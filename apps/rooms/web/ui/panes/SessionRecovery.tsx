// Durable work that stopped before it finished, on a card of its own. Each row
// is one retained operation named from its original request, with the one act
// that moves it on. An unknown upstream outcome stays unknown until the
// original observation resumes.
import { useProgress } from "../presentation.ts";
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
import { useRoomsProjection, useRoomsState } from "../hooks.ts";
import { confirmSentOperations, releaseSentLine, sentLineShown } from "../store.ts";
import { invariant } from "../../../lib/invariant.ts";
import {
	recoveryEnded,
	recoveryFinish,
	recoveryKeep,
	recoveryLead,
	recoveryLetGo,
	recoveryLetGoAsk,
	recoveryLetGoLabel,
	recoveryLetGoSay,
	recoveryLetGoSend,
	recoveryLetGoSendUnshown,
	recoveryListAway,
	recoveryListUnread,
	recoveryOperationDetails,
	recoveryPickUp,
	recoveryReading,
	recoveryRetryUpdates,
	recoveryRowHint,
	recoveryStatus,
	recoverySubject,
	recoveryTitle,
	recoveryUpdatesStopped,
	recoveryWords,
} from "../../../lib/text/recovery.ts";
import { refusalText } from "../../../lib/text/failure.ts";
import { useSayLate } from "../late_refusal.ts";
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
	const shown = useRef(open);
	const sayLate = useSayLate(open);
	useEffect(() => {
		shown.current = open;
		if (open) return;
		setSaid({});
		setEnded({});
	}, [open]);
	// Heard for as long as an act can run, which outlasts the open card. One
	// that did not go through is a notice once the card has closed.
	useEffect(() => {
		const heard = actVerdicts(session.effects, (id, end) => {
			if (shown.current) setEnded((prior) => ({ ...prior, [id]: end }));
			else if (!end.committed) sayLate(end.words, (words) => words);
		});
		verdicts.current = heard;
		return () => {
			heard.stop();
			verdicts.current = null;
		};
	}, [session]);
	const [acting, setActing] = useState<string | null>(null);
	// The open question keeps the row's standing from when it was asked, so a
	// background retry that briefly changes the row cannot take it away.
	const [asking, setAsking] = useState<{ id: string; state: keyof typeof recoveryLetGoSay } | null>(null);
	const projection = useRoomsProjection();
	// One act at a time: each changes the same session's receipts, and two at
	// once would race for them. Letting go removes the receipt for good.
	const recovery = useAsyncAction(
		async (_signal, id: string, act: "complete" | "acquire" | "release", label: string) => {
			setActing(id);
			setSaid((prior) => ({ ...prior, [id]: "" }));
			const run = async () => {
				if (act === "acquire") await session.actions.recoverAcquisition(id);
				else if (act === "complete") await session.completeOperation(id);
				else {
					// A receipt whose result was already adopted is kept: the workspace
					// holds what it made, so a sent line is confirmed, not marked unsent.
					const answer = await session.releaseOperation(id);
					switch (answer) {
						case "released":
							releaseSentLine(projection, id);
							break;
						case "kept":
							confirmSentOperations(projection, new Set([id]));
							break;
						default: {
							const undecided: never = answer;
							invariant(false, `undecided release answer: ${String(undecided)}`);
						}
					}
				}
				if (act === "release") setAsking((open) => open?.id === id ? null : open);
			};
			try {
				const heard = verdicts.current;
				await (heard == null ? run() : heard.run(id, label, run));
			} catch (error) {
				const why = refusalText(error);
				if (shown.current) setSaid((prior) => ({ ...prior, [id]: why }));
				sayLate(why, (words) => recoveryEnded(label, words));
			}
		},
	);
	const convs = useRoomsState((state) => state.convs);
	const { held, onExited } = useHeldModal(open);
	useModalDialog(dialog, onClose, close, open, onExited);
	// The rows, read while the card is open and re-read as the session changes.
	const { rows, changes: items, failure: unread, away } = useOpenChanges(session, open);
	const slow = useProgress(open && rows == null && unread === "");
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
	if (!held) return null;
	const conversation = (id: string) => {
		for (const row of convs.values()) if (row.type !== "directory" && row.persistId === id) return row.id;
		return null;
	};
	const diagnostics = new Map(
		[...session.effects.diagnostics, ...session.actions.diagnostics].map((row) => [row.operation, row]),
	);
	const intents = new Map<string, readonly unknown[] | Record<string, unknown>>();
	for (const operation of session.pendingOperations) intents.set(operation.id, operation.request.originalIntent());
	const isSend = (id: string) => {
		const original = intents.get(id);
		return Array.isArray(original) ? original[2] === "say" : original != null && "upload" in original;
	};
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
	const words = (id: string) => {
		const original = intents.get(id);
		if (!isRetainedCommandIntent(original) || sentLineShown(projection, id)) return null;
		if (!original[3].every((arg): arg is string => typeof arg === "string")) return null;
		return recoveryWords(original[2], original[3]);
	};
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
							<p className="lead soft-reveal" data-revealed={rows != null || slow || undefined}>
								{slow ? recoveryReading : recoveryLead(items.length)}
							</p>
						)}
					{Object.entries(ended).map(([id, end]) => (
						<Said key={id} kind={end.committed ? "success" : "warning"}>{end.words}</Said>
					))}
					<div className={items.length === 0 ? undefined : "group well"}>
						<ul className="entries" id="sessionRecoveryList" aria-busy={rows == null}>
							{items.map((item) => {
								const move = item.act;
								const typed = words(item.id);
								const asked = asking?.id === item.id;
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
											{(move != null || item.letGo) && (
												<div className="actions">
													{!asked && item.letGo && (
														<Button
															variant="quiet"
															disabled={busy != null}
															onClick={() =>
																item.state in recoveryLetGoSay &&
																setAsking({
																	id: item.id,
																	state: item.state as keyof typeof recoveryLetGoSay,
																})}
														>
															{recoveryLetGoAsk}
														</Button>
													)}
													{!asked && move != null && (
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
										{typed != null && <p className="hint">{typed}</p>}
										<p className="hint guidance">{recoveryRowHint[item.state]}</p>
										{asked && (
											<Confirm
												label={recoveryLetGoLabel}
												say={recoveryLetGoSay[asking.state] +
													(isSend(item.id)
														? ` ${
															sentLineShown(projection, item.id)
																? recoveryLetGoSend
																: recoveryLetGoSendUnshown
														}`
														: "")}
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
											<details className="disclosure fold">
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
