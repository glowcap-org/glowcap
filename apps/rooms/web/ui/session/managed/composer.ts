// Submission stays with the initiating draft and conversation through command
// admission, effect completion and exact result acquisition.
import { clearRefusal, remaining, rememberRefusal } from "../../admission_feedback.ts";
import { editLine } from "./edit.ts";
import { withdrawLine } from "./withdraw.ts";
import { postAct } from "./act.ts";
import { upload } from "./upload.ts";
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { Committed } from "./committed.ts";
import type { CommandPowers } from "../../commands.ts";
import { CommandRefused } from "../../commands/types.ts";
import type { RoomsConversationController } from "../../controller/session.ts";
import { interpretComposerSend } from "../../composer/commit.ts";
import { composerLineRefusal, type ComposerPlan, planComposerSend } from "../../composer/send.ts";
import { draftWithMention, recalledDraft } from "../../composer/draft.ts";
import { keptNow, showsRefile } from "../../composer/refile.ts";
import { type Conv, isSessionConv } from "../../conversation.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { DIRECT_SESSION_PLACE, encodePlace, type LinePlace } from "../../../../lib/room/thread_line.ts";
import { type ManagedOperation, ResultAcquisitionError, ResultExpired, TerminalObservationError } from "./operation.ts";
import { CompletedLine, isLineResult } from "./completed_line.ts";
import { composerWords } from "./composer_words.ts";

type Draft = ReturnType<typeof store.draftFor>;
interface Send {
	draft: Draft;
	task: Promise<void>;
	queued?: { draft: Draft; task: Promise<void> };
}

/** How a submitted command's line result settled. `acquired` carries the
 * exact receipt; `degraded` means delivery is known but its result
 * acquisition failed, so the receipt is partial and the original operation
 * retains recovery; `expired` means the line's returned authority expired
 * with an earlier session and it stands as sent, unchangeable. */
type LineSettlement =
	| { kind: "acquired"; completed: CompletedLine }
	| { kind: "degraded"; completed: CompletedLine; failure: ResultAcquisitionError }
	| { kind: "expired" };

/** The partial result a failed acquisition carried, read as the line result
 * the committed send produced. An unprovable shape claims no receipt. */
function degradedCompletion(error: ResultAcquisitionError): CompletedLine {
	const result: unknown = error.result;
	return new CompletedLine(isLineResult(result) ? result : null);
}

type Composer = Pick<
	RoomsConversationController,
	| "setDraft"
	| "cancelChange"
	| "useSessionDraft"
	| "send"
	| "mention"
	| "recallLastSent"
	| "retry"
	| "withdraw"
	| "act"
>;
export function managedComposer(page: RoomsPageContext, session: ManagedRoomsSession, powers: CommandPowers): Composer {
	const projection = page.projection;
	const failures = (error: unknown) => {
		store.toast(projection, "failure", refusalText(error));
	};
	const sending = new Map<string, Send>();
	const {
		awaitEnd,
		forgetEnd,
		holdFiles,
		kept,
		slot,
		clearChanged,
		settleChanged,
		clearChangeOnArrival,
		clearSubmission,
		restoreSubmission,
		giveBack,
		cancelChange,
		lineLeft,
		settleLine,
	} = composerWords(projection, session, (id) => running.has(id));
	// Recovery belongs to the submitted draft. A new draft in the same
	// conversation is a separate gesture; it cannot become an old receipt retry.
	// The session's bounded completion registry retains uncertain submissions.
	const retained = new WeakMap<Draft, string>();
	/** The changes whose gestures run here now, which hear their own ends. */
	const running = new Set<string>();
	/** Complete the change `draft` retains as `id`. The draft lets the id go
	 * once the session holds it no longer, however the completion ended, so a
	 * receipt that left the session is never asked after again. */
	async function completeRetained(draft: Draft, id: string): Promise<void> {
		try {
			await session.completeOperation(id);
		} finally {
			if (!session.pending.includes(id)) retained.delete(draft);
		}
	}
	async function gesture(
		draft: Draft,
		prepare: (id: string) => Promise<ManagedOperation>,
		complete: (command: ManagedOperation, after: Committed) => Promise<void>,
		retain?: (id: string) => void,
	): Promise<void> {
		const previous = retained.get(draft);
		const id = previous ?? crypto.randomUUID();
		running.add(id);
		try {
			if (previous != null) return await completeRetained(draft, previous);
			retained.set(draft, id);
			retain?.(id);
			await session.execute(id, () => prepare(id), async (command, after) => {
				await complete(command, after);
				retained.delete(draft);
			});
		} catch (error) {
			if (!session.pending.includes(id)) retained.delete(draft);
			throw error;
		} finally {
			running.delete(id);
		}
	}
	function setDraft(text: string, thread?: string): void {
		const row = store.activeConv(projection);
		if (row == null) return;
		writeDraft(row, thread, text);
	}
	function writeDraft(row: Conv, thread: string | undefined, text: string): void {
		const key = store.draftKey(row.key, thread);
		store.setDraft(projection, text, key);
		// An edit's words belong to its line, so the session keeps the next
		// message's draft as it was, and a reload never sends them as new.
		if (store.draftFor(projection, key).changing != null) return;
		if (kept(row, thread)) {
			session.drafts.stage(slot(row, thread), text);
			session.drafts.sync(slot(row, thread));
		}
	}
	function submit(thread?: string, toAgent = false): Promise<void> {
		const row = store.activeConv(projection);
		if (
			row == null ||
			(kept(row, thread) && session.drafts.failure(slot(row, thread))?.conflict)
		) {
			return Promise.resolve();
		}
		const key = store.draftKey(row.key, thread);
		const draft = store.draftFor(projection, key);
		const previous = sending.get(key);
		if (previous?.draft === draft) return previous.task;
		// Words given back to the box, unchanged since, go again as they went.
		const written = kept(row, thread) && session.drafts.givenBack(slot(row, thread), draft.text);
		const plan = draft.changing == null ? planComposerSend(row, draft, powers, { toAgent, written }) : undefined;
		const place: LinePlace | undefined = thread != null
			? { kind: "in", word: thread }
			: toAgent && row.type === "dm"
			? { kind: DIRECT_SESSION_PLACE }
			: undefined;
		if (plan?.kind === "nothing") return Promise.resolve();
		if (plan?.kind !== "command" && remaining(projection.get().actionRefusals.get(`send:${key}`)) > 0) {
			return Promise.resolve();
		}
		if (previous == null) return start(row, thread, place, draft, plan);
		if (previous.queued != null) {
			return previous.queued.draft === draft
				? previous.queued.task
				: Promise.reject(new LocalRefusal("composer-busy"));
		}
		// One next gesture per conversation. Send transfers its immutable plan
		// and files out of the editable draft. Later typing cannot cancel that
		// submitted effect or become part of it.
		const cleared = plan?.kind === "command" || plan?.kind === "send"
			? clearSubmission(row, thread, draft)
			: undefined;
		const runQueued = () => {
			if (store.getConv(projection, row.key) == null) return;
			if (cleared == null && store.draftFor(projection, key) !== draft) return;
			return start(row, thread, place, draft, plan, cleared);
		};
		// An uncertain earlier receipt retains its own recovery. It cannot
		// cancel the distinct gesture already submitted behind it.
		const task = previous.task.then(runQueued, runQueued);
		previous.queued = { draft, task };
		return task;
	}
	function start(
		row: Conv,
		thread: string | undefined,
		place: LinePlace | undefined,
		draft: Draft,
		plan?: ComposerPlan,
		cleared?: Draft,
	): Promise<void> {
		// `submit` planned every draft that is not an edit, so one with no
		// plan here changes a line it already sent.
		const key = store.draftKey(row.key, thread);
		if ((plan?.kind === "command" || plan?.kind === "send") && !retained.has(draft)) {
			cleared ??= clearSubmission(row, thread, draft);
		}
		// A line with nothing to upload first ends this member's typing where
		// it arrives, so the conversation's typing waits for it from here. A
		// line that waits on its files, and one still queued behind another
		// gesture, leave the stop to go out when the draft clears, and typing
		// hears of that line when it lands.
		if (
			cleared != null && isSessionConv(row) && thread == null && plan?.kind === "send" &&
			draft.files.length === 0
		) {
			lineLeft(row, cleared);
		}
		clearRefusal(projection, `send:${key}`);
		// A refusal of a send that named its change says all there is to say
		// of the words that change gives back.
		let operation: string | undefined;
		const named = (id: string) => {
			operation = id;
		};
		const task = perform(row, thread, place, draft, named, plan, cleared).catch((error: unknown) => {
			if (!rememberRefusal(projection, `send:${key}`, error, { operation })) throw error;
		}).finally(() => {
			sending.delete(key);
			// A line that neither landed nor came back has an outcome nobody
			// knows yet. Typing does not wait on it.
			settleLine(row, cleared, false);
		});
		sending.set(key, { draft, task });
		return task;
	}
	async function perform(
		row: Conv,
		thread: string | undefined,
		place: LinePlace | undefined,
		draft: Draft,
		named: (operation: string) => void,
		plan?: ComposerPlan,
		cleared?: Draft,
	): Promise<void> {
		const encodedPlace = place == null ? "" : encodePlace(place);
		const original = retained.get(draft);
		if (original != null) {
			// The retained change went through when its completion returns.
			await completeRetained(draft, original);
			return settleChanged(row, thread, draft);
		}
		if (draft.changing != null) {
			if (!isSessionConv(row)) return;
			const item = store.historyOf(projection, row.key).find((line) => line.id === draft.changing);
			if (item?.kind !== "chat" || item.lineId == null || !item.held) {
				throw new LocalRefusal("message-gone");
			}
			const refusal = composerLineRefusal(row, draft.text);
			if (refusal != null) throw new LocalRefusal("message-too-long", { cause: refusal });
			// The change went through, so its draft ends. Run again over the next
			// link, it ends once.
			const changed = () => {
				clearChanged(row, thread, draft);
				return Promise.resolve();
			};
			if (draft.keeping == null) {
				const ended = await editLine(page, session, row.key, item.id, draft.text, changed);
				if (ended === "done") settleChanged(row, thread, draft);
				else if (ended === "uncertain") {
					clearChangeOnArrival(row, thread, item.id, draft, (line) => store.copyShown(line, draft));
				}
				return;
			}
			// A file the draft keeps that the line no longer holds means the line
			// changed since, so its files are not sent again over what is there
			// now. A line that shows this change already took it. Otherwise the
			// draft keeps the line's files as they are now, for the person to
			// review and send.
			const files = item.attachments ?? [];
			if (draft.keeping.some((kept) => !files.some((file) => file.id === kept.id))) {
				if (showsRefile(item, { ...draft, keeping: draft.keeping })) {
					return settleChanged(row, thread, draft);
				}
				const keeping = keptNow(files, draft.keeping);
				store.replaceDraft(projection, store.draftKey(row.key, thread), draft, { ...draft, keeping });
				throw new LocalRefusal(
					keeping.length === draft.keeping.length ? "message-selection-changed" : "message-files-gone",
				);
			}
			const refile = { text: draft.text, keeping: draft.keeping, files: draft.files };
			await session.drafts.flush(slot(row, thread));
			try {
				await gesture(
					draft,
					(operation) =>
						upload(
							session,
							operation,
							row.persistId,
							draft.text,
							[],
							draft.files,
							"",
							item.lineId,
							(item.attachments ?? []).flatMap((file, i) =>
								draft.keeping?.some((kept) => kept.id === file.id) ? [i] : []
							),
						),
					async (command, after) => {
						await session.actions.acquireLine(row.persistId, command, after);
						await changed();
					},
				);
			} catch (error) {
				// A refile whose result expired went through.
				if (!(error instanceof ResultExpired)) {
					if (LocalRefusal.is(error, "receipt-lost")) {
						clearChangeOnArrival(row, thread, item.id, draft, (line) => showsRefile(line, refile));
					}
					throw error;
				}
				settleChanged(row, thread, draft);
			}
			return;
		}
		// Draft admission and the command both mutate the same workspace. Finish
		// this gesture's clear before starting its effect, retaining the plan.
		if (cleared != null && kept(row, thread)) {
			try {
				await session.drafts.flush(slot(row, thread));
			} catch (error) {
				restoreSubmission(row, thread, cleared, draft, plan?.kind === "send");
				throw error;
			}
		}
		const prepared = interpretComposerSend(projection, row, draft, powers, plan);
		if (prepared == null) {
			if (cleared != null) restoreSubmission(row, thread, cleared, draft);
			return;
		}
		if (prepared.kind === "handled") {
			// The submitted command owns its draft while it settles. The visible
			// composer is ready for the next gesture; refusal restores only that
			// untouched empty draft, never text the reader typed meanwhile.
			cleared ??= clearSubmission(row, thread, draft);
			try {
				await prepared.completion;
			} catch (error) {
				if (cleared != null) restoreSubmission(row, thread, cleared, draft);
				if (error instanceof CommandRefused) {
					store.deliver(projection, row.key, store.sysItem(projection, error.message));
					return;
				}
				throw error;
			}
			store.rememberLastSent(projection, store.draftKey(row.key, thread), prepared.original);
			return;
		} else {
			if (!isSessionConv(row)) return;
			const item = store.chatItem(
				projection,
				store.dirNick(projection, row.dir),
				prepared.text,
				true,
				"sending",
				prepared.files.length === 0
					? undefined
					: prepared.files.map((file) =>
						store.attachmentView(projection, {
							name: file.name,
							mime: file.type || "application/octet-stream",
							size: file.size,
						})
					),
				Date.now(),
				prepared.previewUrls,
			);
			store.deliver(projection, row.key, {
				...item,
				...(place == null ? {} : { place }),
				awaitingReceipt: true,
				retryable: false,
			});
			let confirmed = false;
			/** The send's own change, once the gesture has named it. */
			let sent: string | undefined;
			/** The line arrived: its words stay cleared. */
			const landed = () => {
				// A recovered result confirms again, and the line landed once.
				if (!confirmed) settleLine(row, cleared, true);
				confirmed = true;
				store.rememberLastSent(projection, store.draftKey(row.key, thread), prepared.original);
			};
			const confirm = (completed?: CompletedLine) => {
				landed();
				store.confirmSentLine(
					projection,
					row.key,
					item.id,
					completed?.receipt(session.current) ?? { held: false },
				);
			};
			const settleLineAcquisition = async (
				command: ManagedOperation,
				after: Committed,
			): Promise<LineSettlement> => {
				try {
					return {
						kind: "acquired",
						completed: await session.actions.acquireLine(row.persistId, command, after),
					};
				} catch (error) {
					if (error instanceof ResultAcquisitionError) {
						return { kind: "degraded", completed: degradedCompletion(error), failure: error };
					}
					if (!(error instanceof ResultExpired)) throw error;
					session.finish(command);
					return { kind: "expired" };
				}
			};
			/** A send that did not confirm still settles its presentation
			 * exactly: delivery evidence degrades to a receipt, a commit whose
			 * result expired was delivered, an uncertain observation retains
			 * its recovery, and a terminal refusal restores the cleared draft.
			 * A line the session holds no trace of restores the draft too, and
			 * shows as unconfirmed, because it may have arrived. A line the
			 * room's copy already folded into arrived whatever the send heard,
			 * so it is confirmed, and only a result still to recover is said,
			 * because the line's controls wait on it. Returns whether the send
			 * still has a failure to say. */
			const settleSendFailure = (error: unknown): boolean => {
				if (confirmed) return true;
				const now = store.historyOf(projection, row.key).find((line) => line.id === item.id);
				if (now?.kind === "chat" && store.confirmShown(projection, row.key, now)) {
					landed();
					return error instanceof ResultAcquisitionError;
				}
				if (error instanceof ResultAcquisitionError) {
					confirm(degradedCompletion(error));
					return true;
				}
				// Only the send's own verdict speaks for the line: the draft's
				// write ahead of it is a change of its own.
				if (error instanceof ResultExpired && sent != null) {
					confirm();
					return true;
				}
				// Presentation is not delivery evidence. A retained receipt
				// keeps its original source and cannot authorize a fresh blind
				// send. Words a send gives back, now or when its held receipt
				// ends, come back exactly as they were sent, and leave again if
				// the room's copy arrives (`givesWordsBack`). A send that failed
				// before it named its change sent nothing, so its draft comes
				// back as it was typed, after any message typed since.
				const outcomeRetained = error instanceof TerminalObservationError || retained.has(draft);
				const traceLost = LocalRefusal.is(error, "receipt-lost");
				const words = { ...draft, text: prepared.text };
				if (cleared != null && !outcomeRetained) {
					if (sent == null) restoreSubmission(row, thread, cleared, draft, true);
					else {
						const kind = LocalRefusal.is(error, "not-sent") ? "unsent" : "uncertain";
						giveBack(row, thread, cleared, words, sent, item.id, kind);
					}
				}
				const held = retained.get(draft);
				const emptied = cleared;
				if (emptied != null && held != null) {
					awaitEnd(
						held,
						store.draftKey(row.key, thread),
						emptied,
						(kind) => giveBack(row, thread, emptied, words, held, item.id, kind),
					);
				}
				store.updateItem(projection, row.key, item.id, {
					state: outcomeRetained || traceLost ? "unconfirmed" : "failed",
					retryable: held != null,
					operation: held,
				});
				return true;
			};
			try {
				await session.drafts.flush(slot(row, thread));
				await gesture(
					draft,
					(operation) =>
						prepared.files.length !== 0
							? upload(
								session,
								operation,
								row.persistId,
								prepared.text,
								prepared.previewUrls,
								prepared.files,
								encodedPlace,
							)
							: session.command("say", [
								row.persistId,
								prepared.text,
								JSON.stringify(prepared.previewUrls),
								...(encodedPlace === "" ? [] : ["", "", encodedPlace]),
							], operation),
					async (command, after) => {
						const settlement = await settleLineAcquisition(command, after);
						confirm(settlement.kind === "expired" ? undefined : settlement.completed);
						// Delivery stays confirmed while the original operation
						// retains recovery of its result. A new send is never a
						// recovery action.
						if (settlement.kind === "degraded") throw settlement.failure;
					},
					(operation) => {
						sent = operation;
						named(operation);
						store.updateItem(projection, row.key, item.id, { operation });
						// Its files stay with its change in this tab until it ends.
						if (kept(row, thread)) {
							holdFiles(operation, { conversation: row.persistId, thread, files: draft.files });
						}
					},
				);
			} catch (error) {
				if (settleSendFailure(error)) throw error;
			}
			return;
		}
	}
	return {
		setDraft,
		cancelChange: (thread) => {
			const row = store.activeConv(projection);
			if (row != null) cancelChange(row, thread);
		},
		useSessionDraft: (key) => {
			const row = store.getConv(projection, store.draftConv(key));
			if (row == null || !isSessionConv(row)) return;
			const text = session.drafts.useSessionDraft(slot(row, store.draftThread(key)));
			if (text != null) {
				store.replaceDraft(projection, key, store.draftFor(projection, key), store.NO_DRAFT);
				store.setDraft(projection, text, key);
			}
		},
		mention: (who, thread, conversation) => {
			const row = conversation == null ? store.activeConv(projection) : store.getConv(projection, conversation);
			if (row == null) return;
			const draft = store.draftFor(projection, store.draftKey(row.key, thread));
			writeDraft(row, thread, draftWithMention(draft.text, who));
		},
		recallLastSent: (thread) => {
			const row = store.activeConv(projection);
			if (row == null) return null;
			const key = store.draftKey(row.key, thread);
			const text = recalledDraft(store.draftFor(projection, key), store.lastSentFor(projection, key));
			if (text != null) setDraft(text, thread);
			return text;
		},
		send: (thread, toAgent) => {
			void submit(thread, toAgent).catch(failures);
		},
		retry: (key, id) => {
			const item = store.historyOf(projection, key).find((line) => line.id === id);
			if (item?.kind !== "chat" || item.operation == null || item.state === "sending") return;
			const { operation, state } = item;
			// The line dims while its original observation resumes, then shows
			// the outcome without submitting another send. A receipt the
			// session no longer holds has already ended the line.
			store.updateItem(projection, key, id, { state: "sending" });
			const still = () =>
				store.historyOf(projection, key).some((line) =>
					line.id === id && line.kind === "chat" && line.state === "sending"
				);
			void session.completeOperation(operation).then(() => {
				forgetEnd(operation);
				if (still()) store.confirmSentOperations(projection, new Set([operation]));
			}, (error: unknown) => {
				if (still()) store.updateItem(projection, key, id, { state });
				failures(error);
			});
		},
		act: (key, act, thread) => postAct(session, store.getConv(projection, key), thread, act),
		withdraw: (key, id) => {
			void withdrawLine(page, session, key, id).catch(() => {
				// The original line retains the refusal and exact receipt.
			});
		},
	};
}
