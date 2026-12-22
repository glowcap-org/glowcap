// Submission stays with the initiating draft and conversation through command
// admission, effect completion and exact result acquisition.
import { admissionRefusal, clearRefusal, failureNow, remaining, rememberRefusal } from "../../admission_feedback.ts";
import { editLine } from "./edit.ts";
import { withdrawLine } from "./withdraw.ts";
import { roomCalled } from "../../text.ts";
import { postAct } from "./act.ts";
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { ManagedRoomsSession } from "./session.ts";
import { CommandRefused, CommandShown, type PowersIn } from "../../commands/types.ts";
import type { RoomsConversationController } from "../../controller/session.ts";
import {
	applyComposerPlan,
	composerLineRefusal,
	type ComposerPlan,
	planComposerSend,
	type SubmittedLine,
} from "../../composer/send.ts";
import { draftWithMention, recalledDraft } from "../../composer/draft.ts";
import { type ChatItem, type Conv, holdsUnsent, isSessionConv, type SessionConv } from "../../conversation.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { commandRefused, messageRefusedIn } from "../../../../lib/text/conversation.ts";
import { DIRECT_SESSION_PLACE, encodePlace, type LinePlace } from "../../../../lib/room/thread_line.ts";
import { ResultAcquisitionError, ResultExpired, sendRefused, TerminalObservationError } from "./operation.ts";
import { type CompletedLine, degradedCompletion, settleLineAcquisition } from "./completed_line.ts";
import { TYPING_SOURCE } from "./typing.ts";
import { retainedChanges } from "./retained.ts";
import { sendAgain, sendsAgain } from "./send_again.ts";
import { showOwnDraft } from "./own_draft.ts";
import { keptFiles, uploadLine } from "./upload.ts";

type Draft = ReturnType<typeof store.draftFor>;
interface Send {
	draft: Draft;
	task: Promise<void>;
	queued?: { draft: Draft; task: Promise<void> };
}

type Composer = Pick<
	RoomsConversationController,
	| "setDraft"
	| "startCommand"
	| "resumeDraft"
	| "useSessionDraft"
	| "send"
	| "mention"
	| "recallLastSent"
	| "retry"
	| "withdraw"
	| "act"
>;
export function managedComposer(page: RoomsPageContext, session: ManagedRoomsSession, powersIn: PowersIn): Composer {
	const projection = page.projection;
	const failures = (error: unknown) => {
		store.toast(projection, "failure", refusalText(error));
	};
	const sending = new Map<string, Send>();
	const { retained, completeRetained, gesture } = retainedChanges(session);
	/** Cleared drafts whose lines typing waits for. */
	const linesOut = new WeakSet<Draft>();
	/** The change `draft` made to a line went through. Unless another draft took
	 * its place, the composer of `row` at `thread` returns to the reader's own. */
	function clearChanged(row: Conv, thread: string | undefined, draft: Draft): void {
		if (draft.changing == null) return;
		if (store.finishChange(projection, store.draftKey(row.key, thread), draft)) takeUp(row, thread);
	}
	/** Show the reader's own draft of `row` at `thread` once nothing stands over
	 * it. Another tab may have sent or rewritten it meanwhile, so its words are
	 * the ones the session keeps. Returns what the composer then holds. */
	function takeUp(row: Conv, thread: string | undefined): Draft {
		const key = store.draftKey(row.key, thread);
		if (isSessionConv(row) && kept(row, thread)) {
			const id = slot(row, thread);
			showOwnDraft(projection, session.drafts, id, key, session.drafts.shown(id));
		}
		return store.draftFor(projection, key);
	}
	const kept = (row: Conv, thread: string | undefined) => store.sessionKeeps(row, thread);
	/** The key the session keeps the draft of `row` at `thread` under. */
	const slot = (row: SessionConv, thread: string | undefined) => store.draftKey(row.persistId, thread);
	function setDraft(text: string, thread?: string): void {
		const row = store.activeConv(projection);
		if (row == null) return;
		writeDraft(row, thread, text);
	}
	function writeDraft(row: Conv, thread: string | undefined, text: string): void {
		store.setDraft(projection, text, store.draftKey(row.key, thread));
		keep(row, thread);
	}
	/** Give the session the reader's own words in the composer of `row` at
	 * `thread`. What stands over them stays on this page. */
	function keep(row: Conv, thread: string | undefined): void {
		const draft = store.draftFor(projection, store.draftKey(row.key, thread));
		if (!isSessionConv(row) || !kept(row, thread) || store.standsOver(draft)) return;
		session.drafts.stage(slot(row, thread), draft.text);
		session.drafts.sync(slot(row, thread));
	}
	/** Seconds the composer at `key` still waits before it may send. */
	const waitOf = (key: string) => remaining(projection.get().actionRefusals.get(`send:${key}`));
	/** Refuse a line that was waiting behind the one that met a wait. */
	function heldToWait(key: string): void {
		const wait = projection.get().actionRefusals.get(`send:${key}`);
		if (wait != null && remaining(wait) > 0) throw failureNow(wait);
	}
	function submit(thread?: string, toAgent = false): Promise<void> {
		const row = store.activeConv(projection);
		if (row == null) return Promise.resolve();
		const key = store.draftKey(row.key, thread);
		const draft = store.draftFor(projection, key);
		if (
			isSessionConv(row) && kept(row, thread) && !store.standsOver(draft) &&
			session.drafts.failure(slot(row, thread))?.conflict
		) {
			return Promise.resolve();
		}
		const previous = sending.get(key);
		if (previous?.draft === draft) return previous.task;
		const plan = draft.changing == null ? planComposerSend(row, draft, powersIn(row), toAgent) : undefined;
		const place: LinePlace | undefined = thread != null
			? { kind: "in", word: thread }
			: toAgent && row.type === "dm"
			? { kind: DIRECT_SESSION_PLACE }
			: undefined;
		if (plan?.kind === "nothing") return Promise.resolve();
		if (plan?.kind !== "command" && waitOf(key) > 0) {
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
			? clearSubmission(row, thread, draft, plan)
			: undefined;
		store.setSendWaiting(projection, key, true);
		const runQueued = () => {
			store.setSendWaiting(projection, key, false);
			if (store.getConv(projection, row.key) == null) {
				// It left the composer, so losing it with its conversation is said.
				if (cleared != null) throw new LocalRefusal("conversation-gone");
				return;
			}
			if (cleared == null && store.draftFor(projection, key) !== draft) return;
			return start(row, thread, place, draft, plan, cleared);
		};
		// An uncertain earlier receipt retains its own recovery. It cannot
		// cancel the distinct gesture already submitted behind it.
		const task = previous.task.then(runQueued, runQueued);
		previous.queued = { draft, task };
		return task;
	}
	function clearSubmission(
		row: Conv,
		thread: string | undefined,
		draft: Draft,
		plan: Pick<ComposerPlan, "kind">,
	): Draft | undefined {
		const key = store.draftKey(row.key, thread);
		const next = store.draftAfter(draft);
		// A command carries no files, so any picked beside it stay for the next line.
		const files = plan.kind === "command" ? draft.files : [];
		const left = files.length === 0 ? next : { ...next, files: [...next.files, ...files] };
		if (!store.replaceDraft(projection, key, draft, left)) return;
		if (store.standsOver(draft)) return takeUp(row, thread);
		keep(row, thread);
		return store.draftFor(projection, key);
	}
	function restoreSubmission(row: Conv, thread: string | undefined, cleared: Draft, draft: Draft): boolean {
		settleLine(row, cleared, false);
		const restored = store.replaceDraft(projection, store.draftKey(row.key, thread), cleared, draft);
		if (restored) keep(row, thread);
		return restored;
	}
	/** Hand back a command that did not go through: to the composer, or as the
	 * last thing sent once words typed since hold it. Says whether the composer
	 * took it. */
	function giveBack(row: Conv, thread: string | undefined, cleared: Draft | undefined, draft: Draft): boolean {
		if (cleared != null && restoreSubmission(row, thread, cleared, draft)) return true;
		store.rememberLastSent(projection, store.draftKey(row.key, thread), draft.text);
		return false;
	}
	/** Say why a command was refused where it was typed, whatever refused it.
	 * With the composer taken, the next line sent replaces it as the last, so
	 * the refusal repeats it. */
	function sayCommandRefused(row: Conv, command: string, returned: boolean, error: unknown): void {
		if (store.getConv(projection, row.key) == null) throw error;
		const why = error instanceof CommandRefused ? error.message : refusalText(error);
		store.deliver(projection, row.key, store.sysItem(projection, returned ? why : commandRefused(command, why)));
	}
	/** Typing in `row` hears what became of the line `cleared` left as. When
	 * it waited for the line it hears the first answer. A line it did not
	 * wait for, an uploaded one or one whose answer came late, is told only
	 * when it lands, because it ended this member's typing where it arrived. */
	function settleLine(row: Conv, cleared: Draft | undefined, landed: boolean): void {
		if (cleared == null || !isSessionConv(row)) return;
		const waited = linesOut.delete(cleared);
		if (!waited && !landed) return;
		if (store.getConv(projection, row.key) == null) return session.typing.forget(row.persistId);
		const told = waited
			? session.typing.lineSettled(row.persistId, landed)
			: session.typing.lineLanded(row.persistId);
		void told.catch((error: unknown) => {
			store.noteTrouble(projection, TYPING_SOURCE, refusalText(error));
		});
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
			cleared ??= clearSubmission(row, thread, draft, plan);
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
			session.typing.lineLeft(row.persistId);
			linesOut.add(cleared);
		}
		if (waitOf(key) === 0) clearRefusal(projection, `send:${key}`);
		const task = perform(row, thread, place, draft, plan, cleared).catch((error: unknown) => {
			const open = store.getConv(projection, row.key) != null;
			if (open && rememberRefusal(projection, `send:${key}`, error)) return;
			if (!open || plan?.kind !== "send" || projection.get().activeKey === row.key) throw error;
			const where = row.type === "room" ? roomCalled(row.id, row.held) : row.id;
			store.toast(projection, "failure", messageRefusedIn(where, refusalText(error)));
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
		plan?: ComposerPlan,
		cleared?: Draft,
	): Promise<void> {
		const key = store.draftKey(row.key, thread);
		const original = retained.get(draft);
		if (original != null) {
			// The retained change went through when its completion returns.
			await completeRetained(draft, original);
			return clearChanged(row, thread, draft);
		}
		if (draft.changing != null) {
			if (!isSessionConv(row)) return;
			heldToWait(key);
			const item = store.historyOf(projection, row.key).find((line) => line.id === draft.changing);
			if (item?.kind !== "chat" || item.lineId == null || !item.held) {
				throw new LocalRefusal("message-gone");
			}
			const refusal = composerLineRefusal(row, draft.text);
			if (refusal != null) throw new LocalRefusal("message-too-long", { cause: refusal });
			if (draft.keeping == null && draft.files.length === 0) {
				if (await editLine(page, session, row.key, item.id, draft.text)) clearChanged(row, thread, draft);
				return;
			}
			const keptAt = keptFiles(draft, item.attachments ?? []);
			if (keptAt == null) throw new LocalRefusal("message-selection-changed");
			try {
				await gesture(
					draft,
					(operation) =>
						uploadLine(
							session,
							operation,
							row.persistId,
							draft.text,
							[],
							draft.files,
							"",
							item.lineId,
							keptAt,
						),
					async (command, after) => {
						await session.actions.acquireLine(row.persistId, command, after);
						clearChanged(row, thread, draft);
					},
				);
			} catch (error) {
				// A refile whose result expired went through.
				if (!(error instanceof ResultExpired)) throw error;
				clearChanged(row, thread, draft);
			}
			return;
		}
		// Draft admission and the command both mutate the same workspace. Finish
		// this gesture's clear before starting its effect, retaining the plan.
		let unsaved: { error: unknown } | undefined;
		if (cleared != null && isSessionConv(row) && kept(row, thread)) {
			try {
				await session.drafts.flush(slot(row, thread));
			} catch (cause) {
				const error = sendRefused(cause);
				// What stood over the reader's draft is no part of it, so a draft
				// that cannot be kept holds nothing back. The composer says why.
				if (!store.standsOver(draft)) {
					if (plan?.kind !== "send") {
						const returned = giveBack(row, thread, cleared, draft);
						return sayCommandRefused(row, draft.text, returned, error);
					}
					if (!restoreSubmission(row, thread, cleared, draft)) unsaved = { error };
					// A line with nowhere to return to is shown below as not sent.
					if (unsaved == null) throw error;
				}
			}
		}
		const powers = powersIn(row);
		const prepared = applyComposerPlan(plan ?? planComposerSend(row, draft, powers), row, powers);
		if (prepared.kind === "nothing") return;
		if (prepared.kind === "refused") {
			// One refused before it left the composer is still there.
			const returned = cleared == null || giveBack(row, thread, cleared, draft);
			return sayCommandRefused(row, draft.text, returned, new CommandRefused(prepared.why));
		}
		if (prepared.kind === "handled") {
			// The submitted command owns its draft while it settles. The visible
			// composer is ready for the next gesture; refusal restores only that
			// untouched empty draft, never text the reader typed meanwhile.
			cleared ??= clearSubmission(row, thread, draft, { kind: "command" });
			try {
				await prepared.completion;
			} catch (error) {
				// An expired result says the command went through, and one the
				// reader left for another conversation is given up, so neither
				// offers its text again.
				const left = error instanceof DOMException && error.name === "AbortError";
				const done = left || error instanceof ResultExpired;
				const returned = giveBack(row, thread, done ? undefined : cleared, draft);
				if (left || error instanceof CommandShown) return;
				// A wait the command met is its own. Filed under this
				// conversation it would hold ordinary lines to it.
				return sayCommandRefused(row, prepared.original, returned || done, error);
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
			const key = store.draftKey(row.key, thread);
			return await sendLine(row, thread, place, draft, prepared, item.id, cleared, async () => {
				if (unsaved != null) throw unsaved.error;
				heldToWait(key);
				try {
					await session.drafts.flush(slot(row, thread));
				} catch (error) {
					// As above, their own draft holds back nothing written over it.
					if (!store.standsOver(draft)) throw sendRefused(error);
				}
			});
		}
	}
	/** Send `submitted` as the line shown as `id`. `ready` runs before anything
	 * leaves, and refuses the line by throwing. */
	async function sendLine(
		row: SessionConv,
		thread: string | undefined,
		place: LinePlace | undefined,
		draft: Draft,
		submitted: SubmittedLine,
		id: number,
		cleared?: Draft,
		ready?: () => Promise<void>,
	): Promise<void> {
		const shown = () => {
			const line = store.historyOf(projection, row.key).find((line) => line.id === id);
			return line?.kind === "chat" ? line : undefined;
		};
		/** The name of an earlier send of this line nobody has an answer to. It
		 * may have arrived, whatever becomes of this one. */
		const inDoubt = shown()?.correlation;
		const encodedPlace = place == null ? "" : encodePlace(place);
		let confirmed = false;
		/** The send's own change, once the gesture has named it. */
		let sent: string | undefined;
		const confirm = (completed?: CompletedLine) => {
			// A recovered result confirms again, and the line landed once.
			if (!confirmed) settleLine(row, cleared, true);
			confirmed = true;
			store.confirmSentLine(
				projection,
				row.key,
				id,
				completed?.receipt(session.current) ?? { held: false },
			);
			store.rememberLastSent(projection, store.draftKey(row.key, thread), submitted.original);
		};
		/** A send that did not confirm still settles its presentation
		 * exactly: delivery evidence degrades to a receipt, a commit whose
		 * result expired was delivered, an uncertain observation retains
		 * its recovery, and a terminal refusal restores the cleared draft.
		 * A line the session holds no trace of restores the draft too, and
		 * shows as unconfirmed, because it may have arrived. So does one an
		 * earlier send of is in doubt. */
		const settleSendFailure = (error: unknown) => {
			if (confirmed) return;
			if (error instanceof ResultAcquisitionError) {
				confirm(degradedCompletion(error));
				return;
			}
			// Only the send's own verdict speaks for the line: the draft's
			// write ahead of it is a change of its own.
			if (error instanceof ResultExpired && sent != null) {
				confirm();
				return;
			}
			// Presentation is not delivery evidence. A retained receipt
			// keeps its original source and cannot authorize a fresh blind
			// send.
			const outcomeRetained = error instanceof TerminalObservationError || retained.has(draft);
			const traceLost = LocalRefusal.is(error, "receipt-lost");
			const unconfirmed = outcomeRetained || traceLost || inDoubt != null;
			const line = shown();
			const landed = line?.lineId != null || line?.history != null;
			const again = line?.again != null;
			if (unconfirmed && landed) {
				// The room's copy already named this line, so it went through.
				store.updateItem(projection, row.key, id, {
					state: undefined,
					awaitingReceipt: undefined,
					retryable: retained.has(draft),
					operation: retained.get(draft),
					unsent: undefined,
				});
				return;
			}
			// A line that can be sent again under its first name, and one whose
			// receipt is held, keep their words. Any other goes back to the
			// composer, unless words typed since hold it. What stays on its line
			// stays there whole, files and all.
			const returned = !outcomeRetained && !(unconfirmed && again) &&
				cleared != null && restoreSubmission(row, thread, cleared, draft);
			store.updateItem(projection, row.key, id, {
				state: unconfirmed ? "unconfirmed" : "failed",
				retryable: retained.has(draft),
				operation: retained.get(draft),
				unsent: returned ? undefined : { draft, submitted },
				// The composer counts a wait down, so the line does not repeat it.
				sendFailure: admissionRefusal(error) == null ? refusalText(error) : undefined,
				// A receipt that left still names the line for the room's copy.
				...(inDoubt == null && unconfirmed && !retained.has(draft) && sent != null
					? { correlation: sent }
					: {}),
			});
		};
		try {
			await ready?.();
			await gesture(
				draft,
				(operation) =>
					submitted.files.length !== 0
						? uploadLine(
							session,
							operation,
							row.persistId,
							submitted.text,
							submitted.previewUrls,
							submitted.files,
							encodedPlace,
						)
						: session.command("say", [
							row.persistId,
							submitted.text,
							JSON.stringify(submitted.previewUrls),
							...(encodedPlace === "" ? [] : ["", "", encodedPlace]),
						], operation),
				async (command, after) => {
					const settlement = await settleLineAcquisition(session, row.persistId, command, after);
					confirm(settlement.kind === "expired" ? undefined : settlement.completed);
					// Delivery stays confirmed while the original operation
					// retains recovery of its result. A new send is never a
					// recovery action.
					if (settlement.kind === "degraded") throw settlement.failure;
				},
				(operation) => {
					sent = operation;
					const args = [
						row.persistId,
						submitted.text,
						JSON.stringify(submitted.previewUrls),
						"",
						"",
						encodedPlace,
					];
					store.updateItem(projection, row.key, id, {
						operation,
						...(row.type === "room" && submitted.files.length === 0
							? { again: { name: operation, args } }
							: {}),
					});
				},
			);
		} catch (error) {
			settleSendFailure(error);
			throw error;
		}
	}
	/** Send a line the log still offers to send, under its first name when the
	 * room can match it by that, and afresh when it holds what it was to send.
	 * It left the composer, so what is typed there now neither holds it back
	 * nor goes with it. A wait the composer is under holds the line too, and
	 * one the line meets holds the composer. Says whether it offers either. */
	function sendFromLog(row: SessionConv, item: ChatItem): boolean {
		const { id, again, unsent } = item;
		const first = sendsAgain(item) ? again : undefined;
		if (first == null && (unsent == null || !holdsUnsent(item))) return false;
		const thread = item.place?.kind === "in" ? item.place.word : undefined;
		const place = store.draftKey(row.key, thread);
		const wait = `send:${place}`;
		const send = async () => {
			heldToWait(place);
			clearRefusal(projection, wait);
			if (first != null) return await sendAgain(page, session, row, { id, again: first });
			if (unsent == null) return;
			// The receipt that held this line has ended, so this send is a new one.
			retained.delete(unsent.draft);
			store.updateItem(projection, row.key, id, { state: "sending", awaitingReceipt: true });
			await sendLine(row, thread, item.place, unsent.draft, unsent.submitted, id);
		};
		const held = waitOf(place) > 0;
		void send().catch((error: unknown) => {
			if (held || !rememberRefusal(projection, wait, error)) failures(error);
		});
		return true;
	}
	return {
		setDraft,
		startCommand: (text) => {
			const row = store.activeConv(projection);
			if (row == null) return;
			// An edit the reader never typed in gives way, and the draft under it
			// is the one the session keeps by now.
			if (store.untouchedOver(store.draftFor(projection, row.key))) {
				store.resumeDraft(projection, row.key);
				takeUp(row, undefined);
			}
			store.startCommand(projection, text, row.key);
			keep(row, undefined);
		},
		resumeDraft: (thread) => {
			const row = store.activeConv(projection);
			if (row == null) return;
			store.resumeDraft(projection, store.draftKey(row.key, thread));
			takeUp(row, thread);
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
			const row = store.getConv(projection, key);
			const item = store.historyOf(projection, key).find((line) => line.id === id);
			if (item?.kind !== "chat") return;
			if (row != null && isSessionConv(row) && sendFromLog(row, item)) return;
			if (item.operation == null || item.state === "sending") return;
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
				if (still()) store.confirmSentOperations(projection, new Set([operation]));
			}, (error: unknown) => {
				if (still()) store.updateItem(projection, key, id, { state });
				failures(error);
			});
		},
		act: (key, act, thread) => postAct(session, store.getConv(projection, key), thread, act),
		withdraw: (key, id) => {
			if (store.discardUnsent(projection, key, id)) return;
			void withdrawLine(page, session, key, id).catch(() => {
				// The original line retains the refusal and exact receipt.
			});
		},
	};
}
