import { ActionFeedback, useActionCooldown } from "../controls/ActionFeedback.tsx";
// The band at the foot of the message column: what other members are typing,
// the formatting hint, the emoji tray, and the field itself.
//
// The draft lives in the store rather than in this component, which is the same
// rule the rest of the page follows and it pays for itself here: the @ button on
// a message and the emoji tray both put text into the draft, and neither of them
// is inside this component. With one owner they are ordinary writes. With the
// draft held locally they would each need a handle reaching in.

import { type ReactNode, useCallback, useEffect, useLayoutEffect, useReducer, useRef, useState } from "react";
import { createPortal } from "react-dom";
import {
	composerAttachedFiles,
	composerCommand,
	composerCommandLike,
	composerFilesOnLine,
	composerMessage,
	composerMessageDirectly,
	composerMessageRoom,
	composerSend,
	composerTakeBack,
} from "../../../lib/text/controls.ts";
import {
	useCoarsePointer,
	useConversationDirectory,
	useDismissOnClickOutside,
	useRoomsState,
	useSessionPermission,
} from "../hooks.ts";
import { draftKey, fillsField, NO_DRAFT, standsOver } from "../store.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { composerReducer, initialComposerState } from "./composer_state.ts";
import { commandIn, movesPage } from "../commands/commands.ts";
import { useLeavePage } from "../behavior/commitment.tsx";
import { useRoomsSession } from "../controller/session.ts";
import { composerSpeaks } from "../content/typing.ts";
import { type Conv, conversationTakesFiles } from "../rooms/conversation.ts";
import { acceptCompletion, type Candidate, type ListedCommand, slashListsCommands } from "../content/complete.ts";
import { useFileDrop } from "../composer/files.ts";
import { useComposerCompletion } from "../composer/completion.ts";
import { Said } from "../controls/Said.tsx";
import { lineCapSaid, roomCalled } from "../content/text.ts";
import { CompletionList, ComposerScope, EmojiTray } from "../composer/pops.tsx";

import { IconButton } from "../controls/IconButton.tsx";
import { kindOf } from "../content/media.ts";
import { FileChip, useTypingSignal } from "../composer/bits.tsx";
import { ComposerEditContext } from "../composer/ComposerContext.tsx";
import { SavedMentions } from "../composer/SavedMentions.tsx";
import { ComposerStatus } from "../composer/status.tsx";
import { DraftSync, useDraftFailure } from "../composer/DraftSync.tsx";
import { markerFor, wrapSelection } from "../composer/keys.ts";
import { useOpenModal } from "../behavior/modal.ts";
import { ComposerTools } from "../composer/ComposerTools.tsx";
import { DraftSpeechButton } from "../composer/DraftSpeechButton.tsx";
import { useComposerFit } from "../composer/fit.tsx";
import { DraftLinkPreviews } from "./LinkPreviews.tsx";
import { useComposerReconnect } from "./ComposerReconnect.tsx";
import { useFolded } from "./writing.tsx";

export function Composer(
	{
		conv,
		thread,
		to,
		agentCommands = null,
		scope = "",
		beside,
	}: {
		conv: Conv | null;
		/** The room thread this composer posts into, or the main stream when
		 * absent. Typing and saved mentions are the main stream's, so a thread's
		 * composer carries neither. */
		thread?: string;
		/** Whom the field says it reaches, when that is not the conversation. */
		to?: string;
		/** The commands of the agent whose session this field writes to, or null
		 * for the conversation's own field. A line to an agent goes as written,
		 * and a slash lists the agent's commands in place of the room's. */
		agentCommands?: readonly ListedCommand[] | null;
		/** The suffix every element id here takes, so two composers on one page
		 * never share one. */
		scope?: string;
		/** What stands in the row by the send. It is drawn there from outside the
		 * form, so a press in it never reaches the form. */
		beside?: ReactNode;
	},
) {
	const canInteract = useSessionPermission("interactWorkspace");
	const mobile = useRoomsState((state) => state.mobile);
	const dir = useConversationDirectory(conv);
	const browser = useRoomsBrowser();
	const openModalFrom = useOpenModal();
	const session = useRoomsSession();
	const leavePage = useLeavePage();
	const id = (name: string) => name + scope;
	const setDraft = useCallback((text: string) => session.setDraft(text, thread), [session, thread]);
	// One key names the draft this composer reads, shows previews of, and edits.
	const draftSlot = conv == null ? null : draftKey(conv.key, thread);
	// The draft changes on every keystroke, so this band reads it and the
	// conversation column around it does not.
	const held = useRoomsState((state) => draftSlot == null ? NO_DRAFT : state.drafts.get(draftSlot) ?? NO_DRAFT);
	const {
		text: draft,
		files: draftFiles,
		previews: draftPreviews,
		changing,
		keeping: draftKeeping,
	} = held;
	const interrupts = standsOver(held);
	const draftId = conv?.type === "room" || (conv?.type === "dm" && thread == null)
		? draftKey(conv.persistId, thread)
		: null;
	const sendKey = `send:${draftSlot ?? ""}`;
	const backOut = () => session.resumeDraft(thread);
	// A failure to keep the reader's own draft waits until that is what shows.
	const syncFailure = useDraftFailure(draftId);
	const draftFailure = interrupts ? undefined : syncFailure;
	const bar = useRef<HTMLDivElement>(null);
	const field = useRef<HTMLTextAreaElement>(null);
	const filePick = useRef<HTMLInputElement>(null);
	const join = useComposerReconnect(conv, field);
	const { open, tall, drafts } = join.writing;
	const [sessions, setSessions] = useState<HTMLElement | null>(null);
	const closeEmoji = useCallback(() => dispatch({ kind: "tray", open: false }), []);
	const [state, dispatch] = useReducer(composerReducer, initialComposerState);
	const { emojiOpen, focused, caret, picked, recalled } = state;
	// While the field stands it takes words, so a connection that drops under a
	// sentence stops the send and nothing else.
	const folded = useFolded({
		slot: draftSlot,
		tall,
		holds: fillsField(held),
		focused,
	});
	const writable = drafts && !folded;
	// A field that takes words takes files, dropped or pasted. A directory has
	// no message to carry one.
	const takesFiles = writable && conv?.type !== "directory";
	const fileDrop = useFileDrop(takesFiles, thread);
	const { trigger, candidates } = useComposerCompletion({
		conv,
		draft,
		state,
		enabled: writable,
		dir,
		agentCommands,
	});
	const listOpen = candidates.length > 0;
	// Where the selection really is. The list is derived from the roster and the
	// live rooms, so it can shrink under a reader mid-token (somebody leaves
	// while an `@` is half-typed, which is ordinary rather than exotic) while the
	// index they had arrowed to is separate state that knew nothing about it.
	// Clamped here rather than repaired in an effect, so there is never a render
	// in which the selection points past the end: out of range, Enter read an
	// absent candidate and the key did nothing at all.
	const pick = Math.min(picked, candidates.length - 1);
	// A new token, a new list: reset the pick.
	const triggerId = trigger === null ? null : `${trigger.kind}:${trigger.start}`;
	useEffect(() => {
		dispatch({ kind: "token", id: triggerId });
	}, [triggerId]);
	useEffect(() => {
		if (recalled !== null && draft !== recalled) dispatch({ kind: "recalled", line: null });
	}, [draft, recalled]);
	// Keep the picked row on screen. The command list is every command this
	// conversation can run and the box holds eight and a half rows, so the arrows
	// walk past the fold: without this a reader presses Down, the highlight
	// leaves the box, and Enter takes a row they cannot see. `nearest` rather
	// than centring, so a pick already in view does not shunt the list under the
	// pointer for no reason. Layout, not paint: the row is picked and scrolled to
	// in one frame rather than flashing at the old offset first.
	useLayoutEffect(() => {
		if (!listOpen) return;
		document.getElementById(`complete${scope}-${pick}`)?.scrollIntoView({ block: "nearest" });
	}, [listOpen, scope, pick]);
	const syncCaret = (box: HTMLTextAreaElement) => dispatch({ kind: "caret", caret: box.selectionStart ?? 0 });
	const accept = (candidate: Candidate) => {
		if (trigger === null) return;
		const next = acceptCompletion(draft, trigger, caret, candidate);
		edit(next.text);
		dispatch({ kind: "caret", caret: next.caret });
		const box = field.current;
		queueMicrotask(() => {
			if (!box) return;
			box.selectionStart = box.selectionEnd = next.caret;
			box.focus();
		});
	};
	// Enter sends on a physical keyboard (Shift+Enter is the newline). On a touch
	// device there is no Shift, so Return inserts a newline and sending is the
	// button's job.
	const coarse = useCoarsePointer();

	// Rooms and direct lines both carry an ephemeral typing level. Sending,
	// blurring, and switching away each stop it by this one condition going
	// false. A pause stops it on the signal's own timer.
	const { edit, typed } = useTypingSignal(
		conv?.key ?? null,
		thread == null && composerSpeaks(conv, { enabled: open, focused, changing, draft }),
		draft,
		session.setTyping,
		setDraft,
	);

	// Never carry a stray tray across a conversation switch. Arriving at a
	// conversation on a wide screen also takes the caret, so you can type at once;
	// on a phone it must not, because forcing the keyboard up would cover the
	// messages you just opened. The field can start taking words after the
	// reader has moved on to another field, such as naming a new room; taking
	// the caret then would close that field under their typing.
	useEffect(() => {
		dispatch({ kind: "tray", open: false });
		if (mobile || !writable) return;
		const held = document.activeElement;
		if (
			held instanceof HTMLElement && held !== field.current &&
			held.matches("input, textarea, select, [contenteditable='true']")
		) return;
		field.current?.focus();
	}, [conv?.key, mobile, writable]);

	useEffect(() => {
		dispatch({ kind: "recalled", line: null });
	}, [conv?.key]);

	// Pressing Edit hands the words over; this hands the caret over with them, at
	// the end of what is being rewritten. Without it the field fills up while the
	// focus stays on the mark that was pressed, and that mark is gone the moment
	// the menu closes, so the focus lands on nothing and a reader has to click
	// into their own sentence before they can change it. On a phone too: the
	// keyboard coming up is what was asked for here, unlike arriving at a
	// conversation.
	useEffect(() => {
		if (changing === undefined) return;
		const box = field.current;
		if (box === null) return;
		box.focus();
		box.setSelectionRange(box.value.length, box.value.length);
	}, [changing]);

	useDismissOnClickOutside(emojiOpen, `.emoji-pop, #emojiBtn${scope}`, closeEmoji);

	const insertAtCursor = (s: string) => {
		const box = field.current;
		if (!box) return;
		const start = box.selectionStart ?? draft.length;
		const end = box.selectionEnd ?? draft.length;
		// The caret comes back first, so the edit is made in a field that has it.
		box.focus();
		edit(draft.slice(0, start) + s + draft.slice(end));
		queueMicrotask(() => {
			box.selectionStart = box.selectionEnd = start + s.length;
		});
	};

	const capSaid = lineCapSaid(conv, draft);
	// Changing a file line can send with an empty field and no new files: removing
	// every file with no caption left is a real instruction. It takes the line
	// down. So a file-line change is always sendable; `draftKeeping` is what says
	// this is one.
	const canSend = draft.trim() !== "" || draftFiles.length > 0 || draftKeeping !== undefined;
	// Editing a file line down to no files and no caption leaves nothing for the
	// message to be, so sending takes it back. That is a real thing to want, it
	// is how the last file comes off a message that was only ever its files, but
	// it must not arrive as a surprise: the bar above says what will happen and
	// the control below stops calling itself Send.
	const emptiesLine = draftKeeping !== undefined && draftKeeping.length === 0 && draftFiles.length === 0 &&
		draft.trim() === "";
	const addressee = to ??
		(conv
			? (conv.type === "dm"
				? composerMessageDirectly(conv.id)
				: conv.type === "room"
				? composerMessageRoom(roomCalled(conv.id, conv.held))
				: composerCommandLike)
			: composerMessage);
	// The placeholder names the addressee. Why nothing can be sent is said once,
	// on the row under the field, where the tools stood: a placeholder is hidden
	// by whatever the reader had already typed. The field is described by it.
	const sendCooldown = useActionCooldown(sendKey);
	// A wait holds messages. A command goes through it, and Enter already
	// sends one where a finger has only this button.
	const commands = changing == null && agentCommands == null;
	const submit = (text = draft) => {
		if (!open) return;
		const send = () => session.send(thread, agentCommands != null);
		// The question can wait on a save, and words changed meanwhile were not sent.
		if (commands && movesPage(text, conv)) {
			leavePage(() => {
				if (field.current?.value === text) send();
			});
		} else send();
	};
	const sendWaits = sendCooldown > 0 && !(commands && (commandIn(draft)?.command.kind ?? "line") !== "line");
	const unavailable = join.why || join.writing.why;
	useComposerFit({ field, band: bar, draft, placeholder: addressee });

	return (
		<ComposerScope.Provider value={scope}>
			<div className="composer" data-arrival="fade" ref={bar} onDragOver={fileDrop.over} onDrop={fileDrop.drop}>
				<EmojiTray
					open={emojiOpen}
					onPick={(glyph) => {
						insertAtCursor(glyph);
						dispatch({ kind: "tray", open: false });
					}}
				/>
				{interrupts && (
					<ComposerEditContext
						id={id("changing")}
						empty={emptiesLine}
						files={draftKeeping !== undefined}
						changes={changing !== undefined}
						dismiss={() => {
							backOut();
							field.current?.focus();
						}}
					/>
				)}
				{conv?.type === "room" && conv.membershipKind === "participant" && !folded &&
					canInteract && changing === undefined && thread == null &&
					<SavedMentions key={conv.key} room={conv} focusDraft={() => field.current?.focus()} />}
				<form
					id={id("composer")}
					data-arrival="fade"
					data-sendable={open || undefined}
					hidden={conv === null}
					onSubmit={(e) => {
						e.preventDefault();
						submit();
					}}
				>
					{listOpen && (
						<CompletionList
							candidates={candidates}
							pick={pick}
							onPick={(picked) => dispatch({ kind: "pick", picked })}
							onAccept={accept}
						/>
					)}
					{
						/* The files a file-line change is keeping, above the newly-picked
					   ones, each removable. A × here drops a file the line already has.
					   A × below drops one about to be added. */
					}
					{draftKeeping !== undefined && draftKeeping.length > 0 && (
						<div className="composer-files" aria-label={composerFilesOnLine}>
							{draftKeeping.map((file, index) => (
								<FileChip
									key={`kept:${file.id}`}
									image={kindOf(file.mime) === "image"}
									name={file.name}
									size={file.size}
									onRemove={() => browser.dropKeptFile(index, draftSlot)}
								/>
							))}
						</div>
					)}
					{draftFiles.length > 0 && (
						<div className="composer-files" aria-label={composerAttachedFiles}>
							{draftFiles.map((file, index) => (
								<FileChip
									key={`${file.name}:${file.size}:${index}`}
									image={kindOf(file.type) === "image"}
									name={file.name}
									size={file.size}
									onRemove={() => browser.removeFile(index, thread)}
								/>
							))}
						</div>
					)}
					{draftSlot != null && conv?.type !== "directory" && (
						<DraftLinkPreviews draft={draftSlot} previews={draftPreviews} />
					)}
					<DraftSync
						id={draftId}
						draft={draftSlot}
						failure={draftFailure}
						files={draftFiles.length > 0}
					/>
					{join.wait}
					<ActionFeedback action={sendKey} />
					<div className="composer-input" data-folded={folded || undefined}>
						<textarea
							id={id("line")}
							ref={field}
							rows={1}
							value={draft}
							placeholder={addressee}
							autoComplete="off"
							autoCapitalize="sentences"
							enterKeyHint="send"
							role="combobox"
							aria-label={conv?.type === "directory" ? composerCommand : composerMessage}
							aria-describedby={unavailable === "" ? undefined : id("composerAvailability")}
							aria-autocomplete="list"
							aria-expanded={listOpen}
							aria-controls={listOpen ? id("completePop") : undefined}
							aria-activedescendant={listOpen ? `complete${scope}-${pick}` : undefined}
							disabled={!writable}
							onChange={(e) => {
								edit(e.target.value);
								syncCaret(e.target);
							}}
							onSelect={(e) => syncCaret(e.currentTarget)}
							onPaste={(e) => {
								// A screenshot on the clipboard arrives as a file with no name
								// worth showing; posting it is what a person means by pasting it
								// here, and the text arm of the same paste is left alone.
								if (!takesFiles) return;
								const files = [...e.clipboardData.files];
								if (files.length === 0) return;
								e.preventDefault();
								browser.addFiles(files, thread);
							}}
							onBlur={() => dispatch({ kind: "focused", held: false })}
							onFocus={() => dispatch({ kind: "focused", held: true })}
							onKeyDown={(e) => {
								// Let native text entry finish before a shortcut, completion, or send.
								if (e.nativeEvent.isComposing) return;
								// Bold, italic, code, and struck out by chord, on whatever is
								// selected. Ahead of everything else because the browser has its
								// own ideas about these chords, and the field is where a reader
								// expects the editor's.
								const marker = markerFor(e);
								if (marker !== null) {
									e.preventDefault();
									const box = e.currentTarget;
									const next = wrapSelection(
										box.value,
										box.selectionStart ?? 0,
										box.selectionEnd ?? 0,
										marker,
									);
									edit(next.text);
									queueMicrotask(() => {
										box.setSelectionRange(next.start, next.end);
										syncCaret(box);
									});
									return;
								}
								// Input and selection events update the store before React commits the
								// next render. A key can arrive in that gap, so only let the rendered
								// completion list consume it when it describes the textarea's live
								// value and caret. The send path already reads current store state.
								const completionCurrent = e.currentTarget.value === draft &&
									(e.currentTarget.selectionStart ?? 0) === caret;
								if (listOpen && completionCurrent) {
									if (e.key === "ArrowDown" || e.key === "ArrowUp") {
										e.preventDefault();
										const step = e.key === "ArrowDown" ? 1 : -1;
										dispatch({ kind: "pickStepped", step, count: candidates.length });
										return;
									}
									// Tab completes whatever is highlighted. Enter does too only
									// while the row has something left to offer, so a command
									// typed out in full runs on Enter rather than being handed
									// back with a space on the end.
									if (e.key === "Tab" || (e.key === "Enter" && candidates[pick].keepsEnter)) {
										e.preventDefault();
										accept(candidates[pick]);
										return;
									}
									if (e.key === "Escape") {
										dispatch({ kind: "dismissed", at: trigger?.start ?? null });
										return;
									}
								}
								if (e.key === "Escape" && emojiOpen) {
									dispatch({ kind: "tray", open: false });
									return;
								}
								// Escape backs out of rewriting a line, or of a command that
								// interrupted a draft, which is the one way out that does not
								// need the mouse. The line stays as posted.
								if (e.key === "Escape" && interrupts) {
									e.preventDefault();
									backOut();
									return;
								}
								// An empty field's Up is otherwise a no-op. Fill it with the last
								// line submitted here, including a command that never appeared in
								// the log. Down restores empty while that recall is still intact.
								if (
									!e.altKey && !e.metaKey && !e.ctrlKey && !e.shiftKey
								) {
									if (
										e.key === "ArrowUp" && changing === undefined &&
										draft.trim() === "" && draftFiles.length === 0
									) {
										const last = session.recallLastSent(thread);
										if (last !== null) {
											e.preventDefault();
											typed();
											dispatch({ kind: "recalled", line: last });
											const box = field.current;
											queueMicrotask(() => {
												if (!box) return;
												box.selectionStart = box.selectionEnd = last.length;
												box.focus();
											});
										}
										return;
									}
									if (e.key === "ArrowDown" && recalled !== null && draft === recalled) {
										e.preventDefault();
										setDraft("");
										dispatch({ kind: "recalled", line: null });
										return;
									}
								}
								if (
									e.key === "Enter" && !e.shiftKey && !coarse
								) {
									e.preventDefault();
									// A native key event can follow the input event before React has
									// committed the controlled value. The controller reads the store, so
									// admit the textarea's current word before asking that controller to
									// send it. `setDraft` is synchronous at the view boundary for both
									// local and attached controllers.
									setDraft(e.currentTarget.value);
									submit(e.currentTarget.value);
								}
							}}
						/>
					</div>
					<input
						ref={filePick}
						id={id("filePick")}
						type="file"
						hidden
						multiple
						onChange={(e) => {
							browser.addFiles([...(e.target.files ?? [])], thread);
							// Clear it, so picking the same file twice in a row is two
							// posts rather than one and then silence.
							e.target.value = "";
						}}
					/>
					<div className="composer-actions">
						<ComposerTools
							// The reason takes the tools' place.
							enabled={open || (writable && unavailable === "")}
							mobile={mobile}
							emojiOpen={emojiOpen}
							onAttach={conversationTakesFiles(conv) ? () => filePick.current?.click() : undefined}
							onToggleEmoji={() => dispatch({ kind: "tray", open: !emojiOpen })}
							onFormatting={conv?.type === "directory"
								? undefined
								: (event) => openModalFrom(event.currentTarget, () => browser.openHelp("writing"))}
						>
							{draftSlot != null && conv?.type !== "directory" && (
								<DraftSpeechButton key={draftSlot} text={draft} mobile={mobile} />
							)}
						</ComposerTools>
						{
							/* Where the tools stood, beside whatever there is to press.
							   Mounted while empty, so a reason is announced as it lands. */
						}
						<Said id={id("composerAvailability")} className="composer-availability guidance" kind="warning">
							{unavailable}
						</Said>
						<div className="composer-sessions" ref={setSessions} />
						{join.press ?? (folded ? null : (
							<IconButton
								id={id("sendBtn")}
								icon={emptiesLine ? "close" : "send"}
								label={emptiesLine ? composerTakeBack : composerSend}
								size={mobile ? "large" : "normal"}
								variant={canSend ? "solid" : "outline"}
								tone={emptiesLine ? "danger" : canSend ? "accent" : "neutral"}
								shape="circle"
								type="submit"
								disabled={!open || !canSend || sendWaits || draftFailure?.conflict}
								onPointerDown={(e) => e.preventDefault()}
							/>
						))}
					</div>
				</form>
				{sessions != null && beside != null && createPortal(beside, sessions)}
				<ComposerStatus
					enabled={writable}
					capSaid={capSaid}
					convKey={thread == null ? conv?.key ?? null : null}
					nick={dir?.nick ?? ""}
					mobile={mobile}
					directory={conv?.type === "directory"}
					commands={slashListsCommands(agentCommands)}
				/>
			</div>
		</ComposerScope.Provider>
	);
}
