// File-picker admission and composer feedback; Rust owns the submitted files.
import type { DragEvent } from "react";
import * as store from "../store.ts";
import { MAX_MESSAGE_FILES } from "../limits.ts";
import type { RoomsPageContext } from "../page.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { useRoomsState, useSessionPermission } from "../hooks.ts";
import { type Conv, conversationTakesFiles } from "../rooms/conversation.ts";
import { writingPhase } from "../store/writing.ts";
import { filesLeftOut, filesNotCarried, tooManyFiles } from "../../../lib/text/attached.ts";

/** Whether a drag carries files. */
export function carriesFiles(event: DragEvent): boolean {
	return event.dataTransfer.types.includes("Files");
}

/** Answer a drag of files, unless a field inside has answered it already. It
 * is caught wherever it lands, so the browser never opens the file and throws
 * the page away. */
function catches(event: DragEvent): boolean {
	if (!carriesFiles(event) || event.defaultPrevented) return false;
	event.preventDefault();
	return true;
}

/** What takes files dropped on the message field of `conv` at `thread`. A
 * field that stands takes the file, as it takes a paste. Where none does, the
 * pointer says so and the file stays where it was. */
export function useFileDrop(conv: Conv | null, thread?: string) {
	const browser = useRoomsBrowser();
	const canInteract = useSessionPermission("interactWorkspace");
	const takes = useRoomsState((state) =>
		conv != null && conv.type !== "directory" &&
		(writingPhase(state, conv) !== "closed" ||
			(canInteract && store.fillsField(state.drafts.get(store.draftKey(conv.key, thread)) ?? store.NO_DRAFT)))
	);
	return {
		takes,
		over(event: DragEvent) {
			if (catches(event) && !takes) event.dataTransfer.dropEffect = "none";
		},
		drop(event: DragEvent) {
			if (catches(event) && takes) browser.addFiles([...event.dataTransfer.files], thread);
		},
	};
}

/** Put files on the draft, whichever way they arrived: the picker, a paste,
 * or a drop. This is the one admission for all three, so a conversation
 * that has no way to carry a file answers them all the same way: the attach
 * control is absent there, and a file that arrives anyway is told why in the
 * log rather than silently ignored. */
export function addFiles(page: RoomsPageContext, files: readonly File[], thread?: string): void {
	const projection = page.projection;
	if (files.length === 0) return;
	const conv = store.activeConv(projection);
	if (!conversationTakesFiles(conv)) {
		store.deliverActive(
			projection,
			store.sysItem(projection, filesNotCarried(conv?.type === "room" ? conv.bridge?.badge ?? null : null)),
		);
		return;
	}
	const key = conv == null ? null : store.draftKey(conv.key, thread);
	const { files: added, keeping = [] } = store.draftFor(projection, key);
	const room = MAX_MESSAGE_FILES - keeping.length - added.length;
	if (room <= 0) {
		store.deliverActive(
			projection,
			store.sysItem(
				projection,
				tooManyFiles(MAX_MESSAGE_FILES),
			),
		);
		return;
	}
	store.addDraftFiles(projection, files.slice(0, room), key);
	const over = files.length - room;
	if (over > 0) {
		store.deliverActive(
			projection,
			store.sysItem(
				projection,
				filesLeftOut(MAX_MESSAGE_FILES, over),
			),
		);
	}
}
