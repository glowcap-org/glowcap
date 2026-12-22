// Submission stays with the initiating draft and conversation through command
// admission, effect completion and exact result acquisition.
import { conversationById } from "./conversation_lookup.ts";
import { admissionRefusal, clearRefusal, remaining, rememberRefusal } from "../../admission_feedback.ts";
import { conversationIdentity } from "./model.ts";
import { editLine } from "./edit.ts";
import { withdrawLine } from "./withdraw.ts";
import { postAct } from "./act.ts";
import * as store from "../../store.ts";
import type { RoomsPageContext } from "../../page.ts";
import type { ManagedRoomsSession } from "./session.ts";
import type { Committed } from "./committed.ts";
import type { CommandPowers } from "../../commands.ts";
import { CommandRefused, CommandShown } from "../../commands/types.ts";
import type { RoomsConversationController } from "../../controller/session.ts";
import { interpretComposerSend } from "../../composer/commit.ts";
import { composerLineRefusal, type ComposerPlan, planComposerSend } from "../../composer/send.ts";
import { draftWithMention, recalledDraft } from "../../composer/draft.ts";
import { type Conv, isSessionConv, type SessionConv } from "../../conversation.ts";
import { applicationModule } from "../../application.ts";
import { pickedSource } from "../../file_source.ts";
import { LocalRefusal, refusalText } from "../../../../lib/text/failure.ts";
import { DIRECT_SESSION_PLACE, encodePlace, type LinePlace } from "../../../../lib/room/thread_line.ts";
import type { RoomsBrowserSource } from "../../../../../../zig-out/wasm/rooms/rooms_browser.js";
import { type ManagedOperation, ResultAcquisitionError, ResultExpired, TerminalObservationError } from "./operation.ts";
import { CompletedLine, isLineResult } from "./completed_line.ts";
import { TYPING_SOURCE } from "./typing.ts";
import { sendAgain } from "./send_again.ts";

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
	"setDraft" | "useSessionDraft" | "send" | "mention" | "recallLastSent" | "retry" | "withdraw" | "act"
>;
export function managedComposer(page: RoomsPageContext, session: ManagedRoomsSession, powers: CommandPowers): Composer {
	const projection = page.projection;
	const failures = (error: unknown) => {
		store.toast(projection, "failure", refusalText(error));
	};
	const sending = new Map<string, Send>();
	// Recovery belongs to the submitted draft. A new draft in the same
	// conversation is a separate gesture; it cannot become an old receipt retry.
	// The session's bounded completion registry retains uncertain submissions.
	const retained = new WeakMap<Draft, string>();
	/** Cleared drafts whose lines typing waits for. */
	const linesOut = new WeakSet<Draft>();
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
		if (previous != null) return await completeRetained(draft, previous);
		const id = crypto.randomUUID();
		retained.set(draft, id);
		try {
			retain?.(id);
			await session.execute(id, () => prepare(id), async (command, after) => {
				await complete(command, after);
				retained.delete(draft);
			});
		} catch (error) {
			if (!session.pending.includes(id)) retained.delete(draft);
			throw error;
		}
	}
	/** Clear `draft`, a change to a line, from `row` at `thread` once its change
	 * went through, unless another draft took its place. Says whether it
	 * cleared, so a clear already written is not written twice. */
	function clearChanged(row: SessionConv, thread: string | undefined, draft: Draft): boolean {
		const key = store.draftKey(row.key, thread);
		if (store.draftFor(projection, key) !== draft) return false;
		store.cancelChange(projection, key);
		session.drafts.stage(slot(row, thread), "");
		return true;
	}
	/** Clear a change draft whose change went through without its own
	 * completion running, as when its result expired, so pressing again does
	 * not repeat it. */
	async function settleChanged(row: Conv, thread: string | undefined, draft: Draft): Promise<void> {
		if (draft.changing == null || !isSessionConv(row) || !clearChanged(row, thread, draft)) return;
		await session.drafts.flush(slot(row, thread));
	}
	/** Whether the draft of `row` at `thread` is kept by the session, which
	 * keeps the conversation's own and each of a room's threads'. */
	const kept = (row: Conv, thread: string | undefined) =>
		isSessionConv(row) && (thread == null || row.type === "room");
	/** The key the session keeps the draft of `row` at `thread` under. */
	const slot = (row: SessionConv, thread: string | undefined) => store.draftKey(row.persistId, thread);
	function setDraft(text: string, thread?: string): void {
		const row = store.activeConv(projection);
		if (row == null) return;
		writeDraft(row, thread, text);
	}
	function writeDraft(row: Conv, thread: string | undefined, text: string): void {
		store.setDraft(projection, text, store.draftKey(row.key, thread));
		if (isSessionConv(row) && kept(row, thread)) {
			session.drafts.stage(slot(row, thread), text);
			session.drafts.sync(slot(row, thread));
		}
	}
	function submit(thread?: string, toAgent = false): Promise<void> {
		const row = store.activeConv(projection);
		if (
			row == null ||
			(isSessionConv(row) && kept(row, thread) && session.drafts.failure(slot(row, thread))?.conflict)
		) {
			return Promise.resolve();
		}
		const key = store.draftKey(row.key, thread);
		const draft = store.draftFor(projection, key);
		const previous = sending.get(key);
		if (previous?.draft === draft) return previous.task;
		const plan = draft.changing == null ? planComposerSend(row, draft, powers, toAgent) : undefined;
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
	function clearSubmission(row: Conv, thread: string | undefined, draft: Draft): Draft | undefined {
		const cleared: Draft = { ...draft, text: "", files: [], previews: [] };
		if (!store.replaceDraft(projection, store.draftKey(row.key, thread), draft, cleared)) return;
		if (isSessionConv(row) && kept(row, thread)) {
			session.drafts.stage(slot(row, thread), "");
			session.drafts.sync(slot(row, thread));
		}
		return cleared;
	}
	function restoreSubmission(row: Conv, thread: string | undefined, cleared: Draft, draft: Draft): void {
		settleLine(row, cleared, false);
		if (
			store.replaceDraft(projection, store.draftKey(row.key, thread), cleared, draft) && isSessionConv(row) &&
			kept(row, thread)
		) {
			session.drafts.stage(slot(row, thread), draft.text);
			session.drafts.sync(slot(row, thread));
		}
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
			session.typing.lineLeft(row.persistId);
			linesOut.add(cleared);
		}
		clearRefusal(projection, `send:${key}`);
		const task = perform(row, thread, place, draft, plan, cleared).catch((error: unknown) => {
			if (!rememberRefusal(projection, `send:${key}`, error)) throw error;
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
		const encodedPlace = place == null ? "" : encodePlace(place);
		const original = retained.get(draft);
		if (original != null) {
			// The retained change went through when its completion returns.
			await completeRetained(draft, original);
			return await settleChanged(row, thread, draft);
		}
		if (draft.changing != null) {
			if (!isSessionConv(row)) return;
			const item = store.historyOf(projection, row.key).find((line) => line.id === draft.changing);
			if (item?.kind !== "chat" || item.lineId == null || !item.held) {
				throw new LocalRefusal("message-gone");
			}
			const refusal = composerLineRefusal(row, draft.text);
			if (refusal != null) throw new LocalRefusal("message-too-long", { cause: refusal });
			// The edit went through, so the draft's clear is a second change the
			// press finishes over the next link. Run again, it clears once and
			// writes once more.
			let cleared = false;
			const draftSlot = slot(row, thread);
			const completeDraft = async (after: Committed) => {
				if (!cleared) cleared = clearChanged(row, thread, draft);
				if (cleared) await after.change(() => session.drafts.flush(draftSlot));
			};
			if (draft.keeping == null) {
				if (await editLine(page, session, row.key, item.id, draft.text, completeDraft)) {
					await settleChanged(row, thread, draft);
				}
				return;
			}
			await session.drafts.flush(draftSlot);
			try {
				await gesture(
					draft,
					(operation) =>
						upload(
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
						await completeDraft(after);
					},
				);
			} catch (error) {
				// A refile whose result expired went through.
				if (!(error instanceof ResultExpired)) throw error;
				await settleChanged(row, thread, draft);
			}
			return;
		}
		// Draft admission and the command both mutate the same workspace. Finish
		// this gesture's clear before starting its effect, retaining the plan.
		if (cleared != null && isSessionConv(row) && kept(row, thread)) {
			try {
				await session.drafts.flush(slot(row, thread));
			} catch (error) {
				restoreSubmission(row, thread, cleared, draft);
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
				// An expired result says the command went through, and one the
				// reader left for another conversation is given up, so neither
				// offers its text again.
				const left = error instanceof DOMException && error.name === "AbortError";
				const done = left || error instanceof ResultExpired;
				if (cleared != null && !done) restoreSubmission(row, thread, cleared, draft);
				if (done) store.rememberLastSent(projection, store.draftKey(row.key, thread), prepared.original);
				if (left || error instanceof CommandShown) return;
				// A wait the command met is its own. Filed under this conversation
				// it would hold ordinary lines to it.
				const why = error instanceof CommandRefused
					? error.message
					: admissionRefusal(error) != null
					? refusalText(error)
					: null;
				if (why !== null) return store.deliver(projection, row.key, store.sysItem(projection, why));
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
			const confirm = (completed?: CompletedLine) => {
				// A recovered result confirms again, and the line landed once.
				if (!confirmed) settleLine(row, cleared, true);
				confirmed = true;
				store.confirmSentLine(
					projection,
					row.key,
					item.id,
					completed?.receipt(session.current) ?? { held: false },
				);
				store.rememberLastSent(projection, store.draftKey(row.key, thread), prepared.original);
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
			 * shows as unconfirmed, because it may have arrived. */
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
				const unconfirmed = outcomeRetained || traceLost;
				const line = store.historyOf(projection, row.key).find((line) => line.id === item.id);
				const landed = line?.kind === "chat" && line.lineId != null;
				const again = line?.kind === "chat" && line.again != null;
				if (unconfirmed && landed) {
					// The room's copy already named this line, so it went through.
					store.updateItem(projection, row.key, item.id, {
						state: undefined,
						awaitingReceipt: undefined,
						retryable: retained.has(draft),
						operation: retained.get(draft),
					});
					return;
				}
				// A line that can be sent again keeps its words on the line.
				if (cleared != null && !outcomeRetained && !(unconfirmed && again)) {
					restoreSubmission(row, thread, cleared, draft);
				}
				store.updateItem(projection, row.key, item.id, {
					state: unconfirmed ? "unconfirmed" : "failed",
					retryable: retained.has(draft),
					operation: retained.get(draft),
					// A receipt that left still names the line for the room's copy.
					...(unconfirmed && !retained.has(draft) && sent != null ? { correlation: sent } : {}),
				});
			};
			try {
				await session.drafts.flush(slot(row, thread));
				await gesture(
					draft,
					(operation) =>
						prepared.files.length !== 0
							? upload(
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
						const args = [
							row.persistId,
							prepared.text,
							JSON.stringify(prepared.previewUrls),
							"",
							"",
							encodedPlace,
						];
						store.updateItem(projection, row.key, item.id, {
							operation,
							...(row.type === "room" && prepared.files.length === 0
								? { again: { name: operation, args } }
								: {}),
						});
					},
				);
			} catch (error) {
				settleSendFailure(error);
				throw error;
			}
			return;
		}
	}
	async function upload(
		operation: string,
		id: string,
		text: string,
		previews: readonly string[],
		files: readonly File[],
		place: string,
		line?: number,
		keep: number[] = [],
	): Promise<ManagedOperation> {
		const original = conversationById(session.current, id);
		if (original == null) throw new LocalRefusal("conversation-gone");
		const identity = conversationIdentity(original);
		const originalLine = line == null ? undefined : original.lines?.find((row) => row.id === line)?.handle;
		session.effects.reserve(operation, line == null ? "say" : "editLine", [
			id,
			...(line == null ? [] : [String(line)]),
		]);
		return await session.perform(
			operation,
			async (workspace) => {
				const snapshot = await session.readNow();
				const current = conversationById(snapshot, id);
				if (
					current == null || conversationIdentity(current) !== identity ||
					(line != null && current.lines?.find((row) => row.id === line)?.handle !== originalLine)
				) {
					throw new LocalRefusal("message-selection-changed");
				}
				// Each preparation reads the picked files again, because wasm
				// consumes a source wrapper during argument conversion.
				const wrappers: RoomsBrowserSource[] = [];
				try {
					for (const file of files) {
						const source = await pickedSource(file);
						wrappers.push(
							new (applicationModule().RoomsBrowserSource)(
								source.name,
								source.mime,
								source.size ?? file.size,
								source.width ?? 0,
								source.height ?? 0,
								source.read,
							),
						);
					}
					return workspace().prepareUpload(
						operation,
						snapshot.revision,
						id,
						text,
						JSON.stringify(previews),
						wrappers.splice(0),
						line == null ? undefined : String(line),
						new Uint32Array(keep),
						place,
					);
				} finally {
					for (const wrapper of wrappers) wrapper.free();
				}
			},
		);
	}
	return {
		setDraft,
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
			if (sendAgain(page, session, key, id, failures)) return;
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
