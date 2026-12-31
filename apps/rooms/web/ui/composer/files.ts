// Where a picked, pasted or dropped file goes, and what the composer says of it.
// Rust owns the submitted files.
import type { DragEvent } from "react";
import * as store from "../store.ts";
import { MAX_MESSAGE_FILES } from "../limits.ts";
import type { RoomsPageContext } from "../page.ts";
import { useRoomsBrowser } from "../controller/browser.ts";
import { conversationTakesFiles } from "../rooms/conversation.ts";
import { filesLeftOut, filesNotCarried, tooManyFiles } from "../../../lib/text/attached.ts";

const carriesFiles = (carried: DataTransfer) => carried.types.includes("Files");

/** Whether a drag carries files over the element that hears it. A dialog's
 * events also reach the component that opened it, which the dialog covers. */
export function filesOver(event: DragEvent): boolean {
	return carriesFiles(event.dataTransfer) && event.currentTarget.contains(event.target as Node);
}

/** Refuse a file dropped where nothing on the page takes it, so the browser
 * never opens it. A message field that takes the file has
 * answered by the time this hears of it, and a file control answers for itself. */
export function refuseStrayFiles(): void {
	const refuse = (event: globalThis.DragEvent) => {
		const { dataTransfer, target } = event;
		if (event.defaultPrevented || dataTransfer == null || !carriesFiles(dataTransfer)) return;
		if (target instanceof Element && target.matches("input[type=file]:enabled")) return;
		event.preventDefault();
		dataTransfer.dropEffect = "none";
	};
	for (const type of ["dragover", "drop"] as const) document.addEventListener(type, refuse);
}

/** Answer files dropped on an element, for the draft at `thread`, while it
 * `takes` them. */
export function useFileDrop(takes: boolean, thread?: string) {
	const browser = useRoomsBrowser();
	/** Answer the drag, unless a field inside this one already has. */
	const taken = (event: DragEvent) => {
		if (!takes || event.defaultPrevented || !filesOver(event)) return false;
		event.preventDefault();
		return true;
	};
	return {
		over: taken,
		drop(event: DragEvent) {
			if (taken(event)) browser.addFiles([...event.dataTransfer.files], thread);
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
